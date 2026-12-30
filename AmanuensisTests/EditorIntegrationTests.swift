import SQLite3
import SwiftUI
import UIKit
import XCTest

@testable import Amanuensis

@MainActor
final class EditorIntegrationTests: XCTestCase {
  private var fixture: EditorFixture!

  override func setUp() async throws {
    try await super.setUp()
    fixture = try EditorFixture()
  }

  override func tearDown() async throws {
    let directory = fixture?.detach()
    fixture = nil
    if let directory {
      try? FileManager.default.removeItem(at: directory)
    }
    try await super.tearDown()
  }

  // MARK: - 1. Failed-write rollback & aborting dependent actions

  func testFailedWriteRestoresSelectionAndAbortsDependentActions() throws {
    fixture.focusEditor()
    fixture.type("abcde")
    fixture.placeCaret(at: 3)
    fixture.assertConsistent(text: "abcde", selection: NSRange(location: 3, length: 0))

    // Force writer SQLite inserts to fail; backspace must restore text and pre-edit caret (3).
    try fixture.setWriterWriteFailureEnabled(true)
    let headBeforeBackspace = fixture.store.book.head
    fixture.expectFailure {
      fixture.textView.deleteBackward()
    }
    XCTAssertEqual(fixture.store.book.head, headBeforeBackspace)
    fixture.assertConsistent(text: "abcde", selection: NSRange(location: 3, length: 0))

    // Clearing the failure and retrying backspace must delete 'c' (not 'b').
    try fixture.setWriterWriteFailureEnabled(false)
    fixture.backspace()
    XCTAssertNil(fixture.store.error)
    fixture.assertConsistent(text: "abde", selection: NSRange(location: 2, length: 0))

    // Verify insertion and selection replacement also restore the pre-edit selection on failure.
    fixture.commitText("hello world")
    fixture.placeCaret(at: 2)
    try fixture.setWriterWriteFailureEnabled(true)
    fixture.expectFailure {
      fixture.textView.insertText("X")
    }
    fixture.assertConsistent(text: "hello world", selection: NSRange(location: 2, length: 0))

    let worldRange = NSRange(location: 6, length: 5)
    fixture.select(worldRange)
    fixture.expectFailure {
      fixture.textView.insertText("there")
    }
    fixture.assertConsistent(text: "hello world", selection: worldRange)

    // Verify failed composition commit aborts dependent actions (undo and proposal application).
    // Because the trigger only blocks writer writes, an unguarded proposal would commit to SQLite.
    let baseHead = fixture.store.book.head
    let capitalizeProposal = Proposal(
      base: baseHead,
      edits: [Edit(offset: 0, removed: "h", inserted: "H")])

    fixture.textView.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0))
    fixture.expectFailure {
      fixture.controller.performUndo(in: fixture.store)
    }
    XCTAssertEqual(fixture.store.book.head, baseHead)
    fixture.assertConsistent(text: "hello world", selection: worldRange)

    fixture.textView.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0))
    var applied = true
    fixture.expectFailure {
      applied = fixture.controller.applyProposal(capitalizeProposal, in: fixture.store)
    }
    XCTAssertFalse(applied)
    XCTAssertEqual(fixture.store.book.head, baseHead)
    fixture.assertConsistent(text: "hello world", selection: worldRange)

    // Once writes recover, retrying the replacement targets the restored "world" selection.
    try fixture.setWriterWriteFailureEnabled(false)
    fixture.type("there")
    XCTAssertNil(fixture.store.error)
    fixture.assertConsistent(text: "hello there", selection: NSRange(location: 11, length: 0))
  }

  // MARK: - 2. IME composition lifecycle & focus transitions

  func testCompositionCommitsOnceAndPreservesCaretAcrossFocusDismissal() {
    fixture.focusEditor()
    XCTAssertFalse(fixture.controller.hasMarkedText)

    // Initial IME composition into an empty document reports marked text while non-empty,
    // and clears it if the composition is erased back to empty.
    fixture.textView.setMarkedText("漢", selectedRange: NSRange(location: 1, length: 0))
    fixture.settle()
    XCTAssertTrue(fixture.controller.hasMarkedText)
    fixture.textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    fixture.textView.unmarkText()
    fixture.settle()
    XCTAssertFalse(fixture.controller.hasMarkedText)

    fixture.commitText("hello ")
    fixture.placeCaret(at: 6)
    let revisionsBefore = fixture.store.book.revisions.count

    // Multiple marked-text updates at the end of the document lengthen it without creating
    // intermediate revisions.
    fixture.textView.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0))
    fixture.textView.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0))
    fixture.textView.setMarkedText("漢", selectedRange: NSRange(location: 1, length: 0))
    fixture.settle()
    XCTAssertTrue(fixture.controller.hasMarkedText)
    XCTAssertEqual(fixture.store.book.revisions.count, revisionsBefore)
    XCTAssertEqual(fixture.store.book.text, "hello ")

    // Dismissing focus via the bound focus state (Done button / switching to Assistant)
    // must commit the composition exactly once and keep the caret after "漢" (offset 7, not 6).
    fixture.controller.documentFocused = false
    fixture.settle()
    XCTAssertFalse(fixture.controller.hasMarkedText)
    XCTAssertEqual(fixture.store.book.revisions.count, revisionsBefore + 1)
    fixture.assertConsistent(text: "hello 漢", selection: NSRange(location: 7, length: 0))

    // Refocusing and typing appends after the committed character (never "hello !漢").
    fixture.focusEditor()
    fixture.type("!")
    fixture.assertConsistent(text: "hello 漢!", selection: NSRange(location: 8, length: 0))
  }

  // MARK: - 3. Composition invalidates stale assistant proposals

  func testCompositionSurvivesAndRejectsStaleProposal() {
    fixture.focusEditor()
    fixture.commitText("hello world")
    let proposal = Proposal(
      base: fixture.store.book.head,
      edits: [Edit(offset: 0, removed: "h", inserted: "H")])

    fixture.select(NSRange(location: 6, length: 5))
    fixture.textView.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0))
    fixture.settle()

    var applied = true
    fixture.expectFailure {
      applied = fixture.controller.applyProposal(proposal, in: fixture.store)
    }

    XCTAssertFalse(applied)
    fixture.assertConsistent(text: "hello 字", selection: NSRange(location: 7, length: 0))
  }

  // MARK: - 4. Stale editor callbacks rejected after undo or assistant edit

  func testStaleEditorCallbacksAreRejectedAfterExternalRevisionChange() {
    fixture.focusEditor()
    fixture.commitText("hello ")
    fixture.commitText("hello world")
    fixture.assertConsistent(text: "hello world", selection: NSRange(location: 11, length: 0))

    // Undo in the store without letting SwiftUI refresh DocumentTextView first.
    let undoneCursor = fixture.store.undo()
    XCTAssertNotNil(undoneCursor)
    XCTAssertEqual(fixture.store.book.text, "hello ")
    XCTAssertEqual(fixture.textView.text, "hello world")

    // Deliver input from the stale UITextView before updateUIView runs.
    fixture.textView.insertText("!")
    fixture.settle()
    XCTAssertEqual(fixture.store.book.text, "hello ")
    XCTAssertEqual(fixture.textView.text, "hello ")

    // Repeat for an assistant edit applied before DocumentTextView refreshes.
    let assistantProposal = Proposal(
      base: fixture.store.book.head,
      edits: [Edit(offset: 0, removed: "hello ", inserted: "greetings ")])
    XCTAssertTrue(
      fixture.store.commit(
        assistantProposal.edits, base: assistantProposal.base, origin: .assistant))
    XCTAssertEqual(fixture.textView.text, "hello ")

    fixture.textView.insertText("?")
    fixture.settle()
    XCTAssertEqual(fixture.store.book.text, "greetings ")
    XCTAssertEqual(fixture.textView.text, "greetings ")
  }

  func testStaleSwiftUIUpdateDoesNotOverwriteNewerTyping() throws {
    @MainActor
    final class SnapshotBox: ObservableObject {
      @Published var text: String
      @Published var revision: UUID
      @Published var tick = 0
      init(text: String, revision: UUID) {
        self.text = text
        self.revision = revision
      }
    }

    struct StaleSnapshotHost: View {
      @ObservedObject var box: SnapshotBox
      @ObservedObject var store: EditorStore
      @ObservedObject var controller: DocumentEditorController
      var body: some View {
        let _ = box.tick
        DocumentTextView(
          text: box.text,
          revision: box.revision,
          liveRevision: { store.book.head },
          isEditable: true,
          isFocused: $controller.documentFocused,
          controller: controller,
          pendingCursor: controller.pendingCursor,
          appliedHighlight: controller.appliedHighlight,
          isVisible: true,
          onCommit: { base, editHint, resultingText, postCaretUTF8, preCaretUTF8 in
            controller.commitEditorChange(
              in: store,
              base: base,
              editHint: editHint,
              resultingText: resultingText,
              postCaretUTF8: postCaretUTF8,
              preCaretUTF8: preCaretUTF8)
          },
          onSelectionChange: { revision, range in
            controller.updateSelection(in: store, revision: revision, range: range)
          },
          onUndo: { controller.performUndo(in: store) },
          onRedo: { controller.performRedo(in: store) }
        )
      }
    }

    let store = fixture.store
    let controller = DocumentEditorController()
    let box = SnapshotBox(text: store.book.text, revision: store.book.head)
    let mounted = try EditorFixture.mount(
      StaleSnapshotHost(box: box, store: store, controller: controller), levelOffset: 2)
    defer {
      mounted.textView.resignFirstResponder()
      EditorFixture.unmount(mounted.window)
    }

    let textView = mounted.textView
    controller.documentFocused = true
    textView.becomeFirstResponder()
    EditorFixture.settle(mounted.window)

    // Type "Q" (rev1), then "m" (rev2) before SwiftUI delivers rev1.
    textView.insertText("Q")
    let rev1 = store.book.head
    XCTAssertEqual(store.book.text, "Q")

    textView.insertText("m")
    XCTAssertEqual(store.book.text, "Qm")
    XCTAssertEqual(textView.selectedRange, NSRange(location: 2, length: 0))

    // Force SwiftUI to deliver the stale rev1 snapshot while the store is already at rev2.
    box.text = "Q"
    box.revision = rev1
    box.tick += 1
    EditorFixture.settle(mounted.window)

    XCTAssertEqual(textView.text, "Qm")
    XCTAssertEqual(textView.selectedRange, NSRange(location: 2, length: 0))

    // Subsequent typing must continue in order without displacing the caret or dropping chars.
    textView.insertText("a")
    XCTAssertEqual(store.book.text, "Qma")
    XCTAssertEqual(textView.text, "Qma")
    XCTAssertEqual(textView.selectedRange, NSRange(location: 3, length: 0))

    // When a snapshot matches the live revision (e.g. after undo), updateUIView still syncs.
    XCTAssertNotNil(store.undo())
    let undoneText = store.book.text
    XCTAssertNotEqual(undoneText, "Qma")
    box.text = undoneText
    box.revision = store.book.head
    box.tick += 1
    EditorFixture.settle(mounted.window)

    XCTAssertEqual(textView.text, undoneText)
  }

  // MARK: - 5. Unicode grapheme safety & editor/assistant selection agreement

  func testUnicodeRestoreAndCaretSelectionAgreement() async throws {
    fixture.focusEditor()

    // 1) Restoring history where the old UTF-16 offset splits a surrogate pair must snap cleanly.
    fixture.commitText("🚀🚀🚀🚀🚀")
    let rocketsRevision = fixture.store.book.head
    fixture.commitText("abcdefghij")
    fixture.placeCaret(at: 3)  // Offset 3 would land inside the second rocket's surrogate pair.

    XCTAssertTrue(fixture.store.restore(rocketsRevision))
    await fixture.settleAsync()
    fixture.assertConsistent(text: "🚀🚀🚀🚀🚀", selection: NSRange(location: 2, length: 0))

    fixture.type("X")
    fixture.assertConsistent(text: "🚀X🚀🚀🚀🚀", selection: NSRange(location: 3, length: 0))

    // 2) Joining two regional indicators into a flag must keep both visible caret and assistant
    // selection on a grapheme boundary so after_selection cannot split the flag.
    fixture.commitText("A🇺 🇸B")
    let joinFlagProposal = Proposal(
      base: fixture.store.book.head,
      edits: [Edit(offset: 5, removed: " ", inserted: "")])
    XCTAssertTrue(fixture.controller.applyProposal(joinFlagProposal, in: fixture.store))
    await fixture.settleAsync()
    fixture.assertConsistent(text: "A🇺🇸B", selection: NSRange(location: 1, length: 0))

    var runner = AgentToolRunner(
      book: fixture.store.book,
      selection: fixture.controller.assistantSelectionRange(in: fixture.store))
    let toolOutput = await runner.execute(
      name: "propose_edits",
      argumentsJSON: """
        {"edits":[{"old_text":"","new_text":"X","insert_at":"after_selection"}]}
        """)
    XCTAssertTrue(
      toolOutput.contains("\"status\":\"staged\""), "Unexpected tool output: \(toolOutput)")
    let flagInsertProposal = try XCTUnwrap(runner.stagedProposal)
    XCTAssertTrue(fixture.controller.applyProposal(flagInsertProposal, in: fixture.store))
    await fixture.settleAsync()
    XCTAssertEqual(fixture.store.book.text, "AX🇺🇸B")
    XCTAssertEqual(fixture.textView.text, "AX🇺🇸B")

    // 3) Undo and redo restore actual pre-edit and post-edit carets, including replacements
    // whose minimal diff is smaller than the replaced word (cat -> bat) and repeated chars.
    fixture.commitText("The cat sat")
    fixture.select(NSRange(location: 4, length: 3))
    fixture.type("bat")
    fixture.assertConsistent(text: "The bat sat", selection: NSRange(location: 7, length: 0))

    fixture.controller.performUndo(in: fixture.store)
    await fixture.settleAsync()
    fixture.assertConsistent(text: "The cat sat", selection: NSRange(location: 4, length: 0))

    fixture.controller.performRedo(in: fixture.store)
    await fixture.settleAsync()
    fixture.assertConsistent(text: "The bat sat", selection: NSRange(location: 7, length: 0))

    fixture.commitText("aaaa")
    fixture.placeCaret(at: 1)
    fixture.type("a")
    fixture.assertConsistent(text: "aaaaa", selection: NSRange(location: 2, length: 0))

    fixture.controller.performUndo(in: fixture.store)
    await fixture.settleAsync()
    fixture.assertConsistent(text: "aaaa", selection: NSRange(location: 1, length: 0))
  }

  // MARK: - 6. Split-view focus expansion and applied proposal highlight overlays

  func testSplitViewFocusExpansionAndAppliedProposalHighlights() throws {
    let hostView = try XCTUnwrap(fixture.hostController.view)

    // Unfocused split view gives Document ~60% of the height and leaves the Assistant pane open.
    fixture.controller.documentFocused = false
    fixture.settle(ticks: 10)
    let unfocusedFrame = fixture.textView.convert(fixture.textView.bounds, to: hostView)
    let unfocusedBottomGap = hostView.keyboardLayoutGuide.layoutFrame.minY - unfocusedFrame.maxY
    XCTAssertGreaterThan(
      unfocusedBottomGap,
      150,
      "Expected unfocused split view to leave room for the Assistant pane, got \(unfocusedBottomGap)pt")

    // Focusing Document expands it to fill available space above the keyboard,
    // leaving only the 44pt Assistant peek strip (works with both software and hardware keyboards).
    fixture.focusEditor()
    fixture.settle(ticks: 15)
    let focusedFrame = fixture.textView.convert(fixture.textView.bounds, to: hostView)
    let focusedBottomGap = hostView.keyboardLayoutGuide.layoutFrame.minY - focusedFrame.maxY
    XCTAssertEqual(
      focusedBottomGap,
      44,
      accuracy: 4.0,
      "Expected focused Document to leave only the 44pt Assistant peek strip, got \(focusedBottomGap)pt")

    // Dismissing focus returns cleanly to the 60/40 split height.
    fixture.controller.documentFocused = false
    fixture.settle(ticks: 15)
    XCTAssertEqual(fixture.textView.bounds.height, unfocusedFrame.height, accuracy: 2.0)

    // Populating a multi-message conversation ending with a ProposalCard, focusing/dismissing
    // the assistant input, adding a selection-context bar, and switching to Document focus and back
    // must keep the bottom of the proposal card completely visible (not partially clipped).
    fixture.commitText("alpha beta gamma")
    for index in 1...11 {
      XCTAssertTrue(
        fixture.store.appendMessage(
          Message(
            fromWriter: index.isMultiple(of: 2),
            text: "Message \(index): " + String(repeating: "context words ", count: 12))))
    }
    let cardProposal = Proposal(
      base: fixture.store.book.head,
      edits: [Edit(offset: 0, removed: "alpha", inserted: "Alpha")])
    XCTAssertTrue(
      fixture.store.appendMessage(
        Message(
          fromWriter: false,
          text: "Here is a proposed revision for the opening word.",
          proposal: cardProposal)))
    fixture.settle(ticks: 20)

    let assistantInput = try XCTUnwrap(
      fixture.findAssistantInputView(), "Could not locate assistant input view")
    let chatScroll = try XCTUnwrap(
      fixture.findConversationScrollView(), "Could not locate conversation scroll view")

    func chatDistanceFromBottom() -> CGFloat {
      let maxOffsetY = max(
        -chatScroll.adjustedContentInset.top,
        chatScroll.contentSize.height + chatScroll.adjustedContentInset.bottom
          - chatScroll.bounds.height)
      return maxOffsetY - chatScroll.contentOffset.y
    }

    assistantInput.becomeFirstResponder()
    fixture.settle(ticks: 15)
    assistantInput.resignFirstResponder()
    fixture.settle(ticks: 20)
    XCTAssertLessThanOrEqual(
      chatDistanceFromBottom(),
      4.0,
      "Expected proposal card to remain fully visible after dismissing assistant focus, gap=\(chatDistanceFromBottom())pt"
    )

    // Selecting text adds the selection-context bar above the composer, shrinking the scroll view
    // by ~22pt; the proposal card bottom must stay visible rather than being clipped by that bar.
    fixture.focusEditor()
    fixture.select(NSRange(location: 0, length: 5))
    fixture.controller.documentFocused = false
    fixture.settle(ticks: 20)
    XCTAssertLessThanOrEqual(
      chatDistanceFromBottom(),
      4.0,
      "Expected proposal card to remain fully visible after switching panes with selection context, gap=\(chatDistanceFromBottom())pt"
    )
    fixture.controller.selectedPassage = nil
    fixture.settle(ticks: 10)

    // Applying a multi-edit assistant proposal creates a single transient highlight overlay
    // covering all visible changed ranges without mutating plain-text storage,
    // and manual typing clears it immediately.
    let proposal = Proposal(
      base: fixture.store.book.head,
      edits: [
        Edit(offset: 11, removed: "gamma", inserted: "GAMMA"),
        Edit(offset: 0, removed: "alpha", inserted: "ALPHA"),
      ])
    XCTAssertTrue(fixture.controller.applyProposal(proposal, in: fixture.store))
    fixture.settle(ticks: 3)

    let textView = try XCTUnwrap(fixture.textView as? DocumentTextView.AmanuensisTextView)
    XCTAssertEqual(fixture.store.book.text, "ALPHA beta GAMMA")
    XCTAssertEqual(textView.activeHighlightOverlayCount, 1)
    XCTAssertGreaterThanOrEqual(textView.activeHighlightCount, 2)

    fixture.focusEditor()
    fixture.type("!")
    XCTAssertEqual(textView.activeHighlightOverlayCount, 0)
    XCTAssertEqual(textView.activeHighlightCount, 0)

    // Applying offscreen edits in both directions on a 100-line document scrolls synchronously
    // and places the highlight overlay inside the destination viewport.
    fixture.controller.documentFocused = false
    let longDoc = (1...100).map { "Line \($0): sample paragraph content here." }.joined(
      separator: "\n")
    fixture.commitText(longDoc)
    textView.setContentOffset(.zero, animated: false)
    fixture.settle(ticks: 3)

    let tailTarget = "Line 100: sample paragraph content here."
    let tailRange = try XCTUnwrap(longDoc.range(of: tailTarget))
    let tailOffset = longDoc.utf8.distance(from: longDoc.startIndex, to: tailRange.lowerBound)
    let tailProposal = Proposal(
      base: fixture.store.book.head,
      edits: [Edit(offset: tailOffset, removed: tailTarget, inserted: "Line 100: UPDATED TAIL")])
    XCTAssertTrue(fixture.controller.applyProposal(tailProposal, in: fixture.store))
    fixture.settle(ticks: 3)
    XCTAssertEqual(textView.activeHighlightOverlayCount, 1)
    XCTAssertGreaterThanOrEqual(textView.activeHighlightCount, 1)
    let tailHighlightFrame = try XCTUnwrap(textView.activeHighlightFrame)
    XCTAssertTrue(
      textView.bounds.intersects(tailHighlightFrame),
      "Expected bottom-of-document highlight \(tailHighlightFrame) to intersect visible bounds \(textView.bounds)"
    )

    let headTarget = "Line 1: sample paragraph content here."
    let headProposal = Proposal(
      base: fixture.store.book.head,
      edits: [Edit(offset: 0, removed: headTarget, inserted: "Line 1: UPDATED HEAD")])
    XCTAssertTrue(fixture.controller.applyProposal(headProposal, in: fixture.store))
    fixture.settle(ticks: 3)
    XCTAssertEqual(textView.activeHighlightOverlayCount, 1)
    XCTAssertGreaterThanOrEqual(textView.activeHighlightCount, 1)
    let headHighlightFrame = try XCTUnwrap(textView.activeHighlightFrame)
    XCTAssertTrue(
      textView.bounds.intersects(headHighlightFrame),
      "Expected top-of-document highlight \(headHighlightFrame) to intersect visible bounds \(textView.bounds)"
    )

    // Deferred highlight when applying a multi-edit spanning lines 1 and 100 while Assistant is
    // focused, then returning focus to Document: highlight must land inside the focused viewport.
    fixture.commitText(longDoc)
    assistantInput.becomeFirstResponder()
    fixture.settle(ticks: 10)

    let spanProposal = Proposal(
      base: fixture.store.book.head,
      edits: [
        Edit(offset: 0, removed: headTarget, inserted: "Line 1: DEFERRED HEAD"),
        Edit(
          offset: tailOffset + ("Line 1: DEFERRED HEAD".utf8.count - headTarget.utf8.count),
          removed: tailTarget,
          inserted: "Line 100: DEFERRED TAIL"),
      ])
    XCTAssertTrue(fixture.controller.applyProposal(spanProposal, in: fixture.store))
    fixture.settle(ticks: 5)
    XCTAssertEqual(textView.activeHighlightOverlayCount, 0)

    // Switch back to Document focus (equivalent to tapping the Document peek strip).
    assistantInput.resignFirstResponder()
    fixture.controller.documentFocused = true

    // Wait until focus, peek-strip geometry, and visible highlight have all settled
    // with unchanged viewport bounds for at least 120 ms.
    var stableBounds: CGRect?
    var stableSince: Date?
    let reachedSettledHighlight = fixture.waitUntil(timeout: 3.0) {
      let docFrame = textView.convert(textView.bounds, to: hostView)
      let bottomGap = hostView.keyboardLayoutGuide.layoutFrame.minY - docFrame.maxY
      let conditionsMet: Bool =
        textView.isFirstResponder
        && abs(bottomGap - 44.0) <= 4.0
        && textView.activeHighlightOverlayCount == 1
        && textView.activeHighlightCount >= 1
        && (textView.activeHighlightFrame.map { textView.bounds.intersects($0) } ?? false)
      guard conditionsMet else {
        stableBounds = nil
        stableSince = nil
        return false
      }
      let now = Date()
      if stableBounds != textView.bounds {
        stableBounds = textView.bounds
        stableSince = now
        return false
      }
      return stableSince.map { now.timeIntervalSince($0) >= 0.12 } ?? false
    }
    XCTAssertTrue(
      reachedSettledHighlight,
      "Expected deferred highlight to settle inside focused viewport; frame=\(String(describing: textView.activeHighlightFrame)) bounds=\(textView.bounds)"
    )
  }

  // MARK: - 8. Multi-document switching, Trash, and in-flight request cancellation

  func testDeniedSharingPreservesDraftAndLocalEditing() throws {
    let store = fixture.store
    let id = try XCTUnwrap(store.activeDocumentID)
    store.setUnsentAssistantDraft("Private question", for: id)
    let started = store.sendAssistantMessage(
      prompt: "Private question",
      selection: nil,
      provider: .openAI,
      model: "test",
      key: "test",
      hasConsent: { _ in false },
      transport: { _ in
        XCTFail("Unexpected assistant request without sharing consent")
        throw URLError(.badURL)
      })
    XCTAssertFalse(started)
    XCTAssertFalse(store.isSendingAssistantRequest)
    XCTAssertTrue(store.book.messages.isEmpty)
    XCTAssertEqual(store.unsentAssistantDraft(for: id), "Private question")

    fixture.focusEditor()
    fixture.type("Local")
    fixture.assertConsistent(text: "Local", selection: NSRange(location: 5, length: 0))
  }

  func testRevokingConsentCancelsInFlightAssistantRequest() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    AssistantConsent.set(.openAI, in: defaults)

    final class Probe: @unchecked Sendable {
      private let lock = NSLock()
      private var _started = false
      private var _canceled = false
      var started: Bool { lock.withLock { _started } }
      var canceled: Bool { lock.withLock { _canceled } }
      func markStarted() { lock.withLock { _started = true } }
      func markCanceled() { lock.withLock { _canceled = true } }
    }
    let probe = Probe()

    let started = fixture.store.sendAssistantMessage(
      prompt: "Draft a summary",
      selection: nil,
      provider: .openAI,
      model: "gpt-test",
      key: "test-key",
      hasConsent: { AssistantConsent.allows($0, in: UserDefaults(suiteName: suite)!) },
      transport: { _ in
        probe.markStarted()
        do {
          try await Task.sleep(for: .seconds(10))
          throw URLError(.timedOut)
        } catch is CancellationError {
          probe.markCanceled()
          throw CancellationError()
        }
      })
    XCTAssertTrue(started)

    let deadline = Date().addingTimeInterval(2)
    while !probe.started && Date() < deadline {
      try? await Task.sleep(for: .milliseconds(15))
    }
    XCTAssertTrue(probe.started)

    AssistantConsent.set(nil, in: defaults, onRevoke: fixture.store.cancelAssistantRequest)

    let cancelDeadline = Date().addingTimeInterval(2)
    while (!probe.canceled || fixture.store.isSendingAssistantRequest) && Date() < cancelDeadline {
      try? await Task.sleep(for: .milliseconds(15))
    }
    XCTAssertTrue(probe.canceled)
    XCTAssertFalse(fixture.store.isSendingAssistantRequest)
    XCTAssertEqual(
      fixture.store.book.messages.map(\.text),
      ["Draft a summary", AssistantClient.requestCanceledText])
  }

  func testMultiDocumentSwitchingCancelsInFlightRequestAndSyncsEditor() async throws {
    final class RequestProbe: @unchecked Sendable {
      private let lock = NSLock()
      private var _started = false
      private var _canceled = false
      private var _followUpBody = ""

      var started: Bool { lock.withLock { _started } }
      var canceled: Bool { lock.withLock { _canceled } }
      var followUpBody: String { lock.withLock { _followUpBody } }

      func markStarted() { lock.withLock { _started = true } }
      func markCanceled() { lock.withLock { _canceled = true } }
      func recordFollowUp(_ body: String) { lock.withLock { _followUpBody = body } }
    }

    let doc1ID = try XCTUnwrap(fixture.store.activeDocumentID)
    XCTAssertTrue(fixture.store.isActiveDocumentPristineBlank)
    XCTAssertFalse(
      fixture.store.createNewDocument(),
      "New document must be a no-op on pristine blank draft")

    fixture.focusEditor()
    fixture.type("First draft")
    fixture.assertConsistent(text: "First draft", selection: NSRange(location: 11, length: 0))
    XCTAssertFalse(fixture.store.isActiveDocumentPristineBlank)

    // Start an assistant request on doc 1 and wait until the transport has actually begun.
    let probe = RequestProbe()
    func waitAsync(timeout: TimeInterval = 2.0, until condition: () -> Bool) async -> Bool {
      let deadline = Date().addingTimeInterval(timeout)
      while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(15))
      }
      return condition()
    }

    let started = fixture.store.sendAssistantMessage(
      prompt: "Rewrite the whole article",
      selection: NSRange(location: 0, length: 5),
      provider: .openAI,
      model: "gpt-4.1-mini",
      key: "test-key",
      hasConsent: { $0 == .openAI },
      transport: { request in
        probe.markStarted()
        do {
          try await Task.sleep(for: .seconds(5))
        } catch {
          probe.markCanceled()
          throw error
        }
        let response = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let body = Data(
          #"{"choices":[{"message":{"role":"assistant","content":"Late reply"}}]}"#.utf8)
        return (body, response)
      })
    XCTAssertTrue(started)
    XCTAssertTrue(fixture.store.isSendingAssistantRequest)
    let transportStarted = await waitAsync { probe.started }
    XCTAssertTrue(
      transportStarted,
      "Expected mock transport to start before switching documents")

    // Fail the new document's initial revision after the switch has begun.
    try fixture.setWriterWriteFailureEnabled(true)
    fixture.expectFailure {
      XCTAssertFalse(fixture.store.createNewDocument())
    }
    try fixture.setWriterWriteFailureEnabled(false)
    XCTAssertEqual(fixture.store.activeDocumentID, doc1ID)
    XCTAssertTrue(fixture.store.isSendingAssistantRequest)
    XCTAssertFalse(probe.canceled)

    // Creating a new document cancels the in-flight request, records cancellation on doc 1,
    // and clears the editor cleanly for doc 2.
    XCTAssertTrue(fixture.store.createNewDocument())
    fixture.settle()
    let doc2ID = try XCTUnwrap(fixture.store.activeDocumentID)
    XCTAssertNotEqual(doc2ID, doc1ID)
    XCTAssertFalse(fixture.store.isSendingAssistantRequest)
    XCTAssertTrue(fixture.store.book.messages.isEmpty)
    fixture.assertConsistent(text: "", selection: NSRange(location: 0, length: 0))

    let transportCanceled = await waitAsync { probe.canceled }
    XCTAssertTrue(
      transportCanceled,
      "Expected in-flight transport to observe cancellation")
    fixture.settle()
    XCTAssertTrue(fixture.store.book.messages.isEmpty)

    // Scoped clearConversation targeting doc 1 while doc 2 is active must be rejected.
    XCTAssertFalse(fixture.store.clearConversation(for: doc1ID))

    // Write into doc 2, select "Second", then switch back to doc 1 and verify the selection
    // does not carry over asynchronously into doc 1.
    fixture.focusEditor()
    fixture.type("Second draft")
    fixture.select(NSRange(location: 0, length: 6))
    fixture.assertConsistent(text: "Second draft", selection: NSRange(location: 0, length: 6))
    XCTAssertEqual(fixture.controller.activeSelectedText(in: fixture.store), "Second")

    XCTAssertTrue(fixture.store.openDocument(doc1ID))
    fixture.settle()
    // Let any queued UIKit selection callback run before checking the assistant's selection.
    await withCheckedContinuation { done in
      DispatchQueue.main.async { done.resume() }
    }
    fixture.assertConsistent(text: "First draft", selection: NSRange(location: 0, length: 0))
    XCTAssertNil(fixture.controller.activeSelectedText(in: fixture.store))
    XCTAssertEqual(
      fixture.store.book.messages.map(\.text),
      ["Rewrite the whole article", AssistantClient.requestCanceledText])

    // Sending a new prompt on doc 1 must NOT replay or merge the interrupted instruction.
    let sentFollowUp = fixture.store.sendAssistantMessage(
      prompt: "Only check my spelling",
      selection: NSRange(location: 0, length: 0),
      provider: .openAI,
      model: "gpt-4.1-mini",
      key: "test-key",
      hasConsent: { $0 == .openAI },
      transport: { request in
        probe.recordFollowUp(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        let response = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let body = Data(
          #"{"choices":[{"message":{"role":"assistant","content":"Looks clean."}}]}"#.utf8)
        return (body, response)
      })
    XCTAssertTrue(sentFollowUp)
    let followUpFinished = await waitAsync { !fixture.store.isSendingAssistantRequest }
    XCTAssertTrue(
      followUpFinished,
      "Expected follow-up assistant request to complete")
    XCTAssertTrue(probe.followUpBody.contains("Only check my spelling"))
    XCTAssertFalse(probe.followUpBody.contains("Rewrite the whole article"))

    // Moving active doc 1 to Trash switches to doc 2 and lists doc 1 in Trash.
    XCTAssertTrue(fixture.store.moveDocumentToTrash(doc1ID))
    fixture.settle()
    XCTAssertEqual(fixture.store.activeDocumentID, doc2ID)
    fixture.assertConsistent(text: "Second draft", selection: NSRange(location: 0, length: 0))
    XCTAssertEqual(fixture.store.trashedDocuments.map(\.id), [doc1ID])

    // Restore doc 1, re-trash it, and permanently delete it.
    XCTAssertTrue(fixture.store.restoreDocumentFromTrash(doc1ID))
    XCTAssertTrue(fixture.store.trashedDocuments.isEmpty)
    XCTAssertEqual(Set(fixture.store.activeDocuments.map(\.id)), [doc1ID, doc2ID])

    XCTAssertTrue(fixture.store.moveDocumentToTrash(doc1ID))
    XCTAssertTrue(fixture.store.permanentlyDeleteTrashedDocument(doc1ID))
    XCTAssertTrue(fixture.store.trashedDocuments.isEmpty)
    XCTAssertEqual(fixture.store.activeDocuments.map(\.id), [doc2ID])
  }

  func testBlankDocumentWithUnsentAssistantDraftSurvivesSwitch() throws {
    let store = fixture.store
    fixture.commitText("Main document")
    let mainID = try XCTUnwrap(store.activeDocumentID)
    XCTAssertTrue(store.createNewDocument())
    fixture.settle()
    let blankID = try XCTUnwrap(store.activeDocumentID)

    let prompt = "Outline my opening chapter"
    let input = try XCTUnwrap(fixture.findAssistantInputView() as? (UIView & UITextInput))
    XCTAssertTrue(input.becomeFirstResponder())
    fixture.settle()
    input.insertText(prompt)
    fixture.settle()
    XCTAssertTrue(store.book.text.isEmpty)
    XCTAssertTrue(store.book.messages.isEmpty)

    XCTAssertTrue(store.openDocument(mainID))
    // Deliver a final edit before SwiftUI has refreshed the previous document's field.
    input.insertText("!")
    fixture.settle()
    XCTAssertEqual(store.unsentAssistantDraft(for: mainID), "")
    let saved = try XCTUnwrap(store.activeDocuments.first { $0.id == blankID })
    XCTAssertTrue(store.openDocument(saved.id))
    fixture.settle()
    let reopened = try XCTUnwrap(fixture.findAssistantInputView() as? UITextInput)
    let range = try XCTUnwrap(
      reopened.textRange(from: reopened.beginningOfDocument, to: reopened.endOfDocument))
    XCTAssertEqual(reopened.text(in: range), prompt + "!")
  }

  func testRenameProposalFlowAppliesAndRejectsCrossDocumentApply() async throws {
    let store = fixture.store
    let doc1ID = try XCTUnwrap(store.activeDocumentID)
    XCTAssertTrue(
      store.commit(
        [.between("", "First line heading\nSome body prose.")],
        base: store.book.head,
        origin: .writer))
    fixture.settle()
    XCTAssertEqual(store.activeDocumentDisplayTitle, "First line heading")
    XCTAssertNil(store.activeDocumentCustomTitle)

    final class Recorder: @unchecked Sendable {
      private let lock = NSLock()
      private var _round = 0
      private var _firstRequestBody = ""

      var firstRequestBody: String { lock.withLock { _firstRequestBody } }

      func nextRound(body: String) -> Int {
        lock.withLock {
          _round += 1
          if _round == 1 { _firstRequestBody = body }
          return _round
        }
      }
    }
    let recorder = Recorder()

    let started = store.sendAssistantMessage(
      prompt: "Suggest a punchy title.",
      selection: NSRange(location: 0, length: 0),
      provider: .openAI,
      model: "gpt-4o",
      key: "sk-test",
      hasConsent: { $0 == .openAI },
      transport: { request in
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        let round = recorder.nextRound(body: body)
        let http = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        if round == 1 {
          let payload = """
            {"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[
              {"id":"call_rename","type":"function","function":{"name":"propose_rename","arguments":"{\\"title\\":\\"Scribe's Notes\\"}"}}
            ]}}]}
            """
          return (Data(payload.utf8), http)
        }
        let payload =
          #"{"choices":[{"message":{"role":"assistant","content":"Here is a shorter title."}}]}"#
        return (Data(payload.utf8), http)
      })
    XCTAssertTrue(started)

    let deadline = Date().addingTimeInterval(2.0)
    while Date() < deadline && store.isSendingAssistantRequest {
      try? await Task.sleep(for: .milliseconds(15))
    }
    XCTAssertFalse(store.isSendingAssistantRequest)
    fixture.settle()

    XCTAssertTrue(
      recorder.firstRequestBody.contains("Document title (auto-derived): First line heading"))
    let reply = try XCTUnwrap(store.book.messages.last)
    let renameProposal = try XCTUnwrap(reply.renameProposal)
    XCTAssertEqual(renameProposal, RenameProposal(title: "Scribe's Notes"))

    // Applying the rename proposal updates the active document title and persists it.
    XCTAssertTrue(store.applyRenameProposal(renameProposal, messageID: reply.id))
    fixture.settle()
    XCTAssertEqual(store.activeDocumentCustomTitle, "Scribe's Notes")
    XCTAssertEqual(store.activeDocumentDisplayTitle, "Scribe's Notes")

    // Switching to another document must prevent applying doc1's rename proposal to doc2.
    XCTAssertTrue(store.createNewDocument())
    let doc2ID = try XCTUnwrap(store.activeDocumentID)
    XCTAssertNotEqual(doc2ID, doc1ID)
    XCTAssertTrue(
      store.commit([.between("", "Second document")], base: store.book.head, origin: .writer))
    XCTAssertFalse(store.applyRenameProposal(renameProposal, messageID: reply.id))
    XCTAssertNil(store.activeDocumentCustomTitle)
    XCTAssertEqual(store.activeDocumentDisplayTitle, "Second document")

    // Clearing custom title via RenameProposal(title: nil) reverts to auto-derived title.
    XCTAssertTrue(store.openDocument(doc1ID))
    let clearMsg = Message(
      fromWriter: false, text: "Revert to first line.", renameProposal: RenameProposal(title: nil))
    XCTAssertTrue(store.appendMessage(clearMsg))
    XCTAssertTrue(store.applyRenameProposal(RenameProposal(title: nil), messageID: clearMsg.id))
    XCTAssertNil(store.activeDocumentCustomTitle)
    XCTAssertEqual(store.activeDocumentDisplayTitle, "First line heading")

    // Reloading doc1 from SQLite confirms both rename proposals persisted cleanly.
    XCTAssertTrue(store.openDocument(doc2ID))
    XCTAssertTrue(store.openDocument(doc1ID))
    XCTAssertEqual(
      store.book.messages.compactMap(\.renameProposal),
      [RenameProposal(title: "Scribe's Notes"), RenameProposal(title: nil)])
  }

  func testCrossDocumentLibraryToolsReadSearchExcludeTrashAndPinCurrentDocument() async throws {
    let store = fixture.store
    let doc1ID = try XCTUnwrap(store.activeDocumentID)
    XCTAssertTrue(
      store.commit(
        [.between("", "Current draft mentions lantern once.")],
        base: store.book.head,
        origin: .writer))
    XCTAssertTrue(store.renameDocument(doc1ID, title: "Active Draft"))

    XCTAssertTrue(store.createNewDocument())
    let doc2ID = try XCTUnwrap(store.activeDocumentID)
    XCTAssertTrue(
      store.commit(
        [.between("", "Line one\nReference note about lantern glow\nLine three")],
        base: store.book.head,
        origin: .writer))
    XCTAssertTrue(store.renameDocument(doc2ID, title: "Field Notes"))

    XCTAssertTrue(store.createNewDocument())
    let trashedID = try XCTUnwrap(store.activeDocumentID)
    XCTAssertTrue(
      store.commit(
        [.between("", "Secret lantern note in trash")],
        base: store.book.head,
        origin: .writer))
    XCTAssertTrue(store.renameDocument(trashedID, title: "Trashed Secret"))
    XCTAssertTrue(store.moveDocumentToTrash(trashedID))

    XCTAssertTrue(store.openDocument(doc1ID))
    fixture.settle()

    final class Recorder: @unchecked Sendable {
      private let lock = NSLock()
      private var _round = 0
      private var _bodies: [String] = []
      var bodies: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _bodies
      }
      func record(body: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        _round += 1
        _bodies.append(body)
        return _round
      }
    }
    let recorder = Recorder()

    let started = store.sendAssistantMessage(
      prompt: "Check my other notes for lantern.",
      selection: NSRange(location: 0, length: 0),
      provider: .openAI,
      model: "gpt-4o",
      key: "sk-test",
      hasConsent: { $0 == .openAI },
      transport: { request in
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        let round = recorder.record(body: body)
        let http = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        if round == 1 {
          // Mutate the current document while the assistant request is in flight: cross-document
          // tools must still see the pinned snapshot of the current document from send time.
          await MainActor.run {
            _ = store.commit(
              [.between(store.book.text, "Edited mid-flight without keyword.")],
              base: store.book.head,
              origin: .writer)
          }
          let payload = """
            {"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[
              {"id":"c1","type":"function","function":{"name":"list_documents","arguments":"{}"}},
              {"id":"c2","type":"function","function":{"name":"search_documents","arguments":"{\\"query\\":\\"lantern\\"}"}},
              {"id":"c3","type":"function","function":{"name":"read_document","arguments":"{\\"document_id\\":\\"\(doc2ID.uuidString)\\",\\"start_line\\":2,\\"end_line\\":2}"}},
              {"id":"c4","type":"function","function":{"name":"read_document","arguments":"{\\"document_id\\":\\"\(doc1ID.uuidString)\\"}"}},
              {"id":"c5","type":"function","function":{"name":"read_document","arguments":"{\\"document_id\\":\\"\(trashedID.uuidString)\\"}"}}
            ]}}]}
            """
          return (Data(payload.utf8), http)
        }
        let payload =
          #"{"choices":[{"message":{"role":"assistant","content":"Found lantern in Field Notes and the current draft."}}]}"#
        return (Data(payload.utf8), http)
      })
    XCTAssertTrue(started)

    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline && store.isSendingAssistantRequest {
      try? await Task.sleep(for: .milliseconds(15))
    }
    XCTAssertFalse(store.isSendingAssistantRequest)
    fixture.settle()

    XCTAssertEqual(recorder.bodies.count, 2)
    let firstBody = recorder.bodies[0]
    let secondBody = recorder.bodies[1]
    XCTAssertTrue(firstBody.contains("Current document ID: \(doc1ID.uuidString)"))
    XCTAssertTrue(firstBody.contains("\"list_documents\""))
    XCTAssertTrue(firstBody.contains("\"search_documents\""))
    XCTAssertTrue(firstBody.contains("\"read_document\""))

    // Parse tool responses from the second request body.
    let secondJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(secondBody.utf8)) as? [String: Any])
    let messages = try XCTUnwrap(secondJSON["messages"] as? [[String: Any]])
    let toolOutputs = Dictionary(
      uniqueKeysWithValues: messages.compactMap { msg -> (String, String)? in
        guard (msg["role"] as? String) == "tool",
          let id = msg["tool_call_id"] as? String,
          let content = msg["content"] as? String
        else { return nil }
        return (id, content)
      })

    let listOutput = try XCTUnwrap(toolOutputs["c1"])
    XCTAssertTrue(listOutput.contains(doc1ID.uuidString))
    XCTAssertTrue(listOutput.contains(doc2ID.uuidString))
    XCTAssertFalse(listOutput.contains(trashedID.uuidString))
    XCTAssertFalse(listOutput.contains("Trashed Secret"))

    let searchOutput = try XCTUnwrap(toolOutputs["c2"])
    XCTAssertTrue(searchOutput.contains("\"total_matching_documents\":2"))
    XCTAssertTrue(searchOutput.contains(doc1ID.uuidString))
    XCTAssertTrue(searchOutput.contains(doc2ID.uuidString))
    XCTAssertFalse(searchOutput.contains(trashedID.uuidString))
    XCTAssertFalse(searchOutput.contains("Secret lantern"))

    let readOther = try XCTUnwrap(toolOutputs["c3"])
    XCTAssertTrue(readOther.contains("Reference note about lantern glow"))
    XCTAssertTrue(readOther.contains("\"is_current\":false"))
    XCTAssertTrue(readOther.contains("\"sliced\":true"))

    let readCurrent = try XCTUnwrap(toolOutputs["c4"])
    XCTAssertTrue(readCurrent.contains("Current draft mentions lantern once."))
    XCTAssertFalse(readCurrent.contains("Edited mid-flight"))
    XCTAssertTrue(readCurrent.contains("\"is_current\":true"))

    let readTrashed = try XCTUnwrap(toolOutputs["c5"])
    XCTAssertTrue(readTrashed.contains("\"error\""))
    XCTAssertFalse(readTrashed.contains("Secret lantern"))
  }

  func testSwitchingDocumentsFromAssistantFocusClearsFocusInSplitView() throws {
    let store = fixture.store
    let doc1ID = try XCTUnwrap(store.activeDocumentID)
    fixture.commitText("First document body")

    XCTAssertTrue(store.createNewDocument())
    let doc2ID = try XCTUnwrap(store.activeDocumentID)
    fixture.commitText("Second document body")
    fixture.settle()

    // Focus the assistant input composer and enter a short draft so UIKit has an active first
    // responder in the assistant pane.
    let assistantInput = try XCTUnwrap(fixture.findAssistantInputView())
    assistantInput.becomeFirstResponder()
    XCTAssertTrue(
      fixture.waitUntil(timeout: 2.0) { assistantInput.isFirstResponder },
      "Assistant input failed to become first responder")
    (assistantInput as? UITextInput)?.insertText("Draft question")
    fixture.settle(ticks: 3)

    // Tap the real Documents toolbar button and wait for sheet presentation to finish.
    XCTAssertTrue(
      fixture.tapToolbarButton(labeled: "Documents"),
      "Could not trigger Documents toolbar button")
    XCTAssertTrue(
      fixture.waitUntil(timeout: 2.0) {
        guard let presented = self.fixture.hostController.presentedViewController else {
          return false
        }
        return presented.transitionCoordinator == nil
      },
      "Documents sheet failed to finish presenting")

    // Switch back to doc1 while the sheet is presented, then dismiss with animation.
    XCTAssertTrue(store.openDocument(doc1ID))
    fixture.hostController.dismiss(animated: true)
    XCTAssertTrue(
      fixture.waitUntil(timeout: 3.0) { self.fixture.hostController.presentedViewController == nil },
      "Documents sheet failed to dismiss")
    fixture.settle(ticks: 10)

    // UIKit must not restore assistant focus after switching documents and dismissing the sheet,
    // while doc2's unsent draft stays preserved.
    XCTAssertEqual(store.activeDocumentID, doc1ID)
    XCTAssertEqual(store.unsentAssistantDraft(for: doc2ID), "Draft question")
    XCTAssertFalse(assistantInput.isFirstResponder)
    XCTAssertFalse(fixture.textView.isFirstResponder)
    XCTAssertFalse(fixture.controller.documentFocused)
    XCTAssertFalse(fixture.hasToolbarButton(labeled: "Done"))

    // Also verify tapping the New document (+) button while assistant is focused clears focus.
    let assistantInputAfter = try XCTUnwrap(fixture.findAssistantInputView())
    assistantInputAfter.becomeFirstResponder()
    XCTAssertTrue(
      fixture.waitUntil(timeout: 2.0) { assistantInputAfter.isFirstResponder },
      "Assistant input failed to refocus before creating new document")

    XCTAssertTrue(
      fixture.tapToolbarButton(labeled: "New document"),
      "Could not trigger New document toolbar button")
    fixture.settle(ticks: 10)

    XCTAssertNotEqual(store.activeDocumentID, doc1ID)
    XCTAssertNotEqual(store.activeDocumentID, doc2ID)
    XCTAssertFalse(assistantInputAfter.isFirstResponder)
    XCTAssertFalse(fixture.textView.isFirstResponder)
    XCTAssertFalse(fixture.controller.documentFocused)
    XCTAssertFalse(fixture.hasToolbarButton(labeled: "Done"))
  }
}

// MARK: - Reusable Test Fixture

@MainActor
private final class EditorFixture {
  let directory: URL
  let databaseURL: URL
  let store: EditorStore
  let controller: DocumentEditorController
  let window: UIWindow
  let hostController: UIHostingController<Workspace>
  let textView: UITextView

  init() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("amanuensis-ui-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    databaseURL = directory.appendingPathComponent("notebook.sqlite")

    store = EditorStore(directory: directory)
    XCTAssertFalse(store.locked, "Store failed to open test database: \(store.error ?? "unknown")")

    controller = DocumentEditorController()
    let mounted = try Self.mount(Workspace(store: store, editor: controller))
    window = mounted.window
    hostController = mounted.host
    textView = mounted.textView
    settle()
  }

  func detach() -> URL {
    store.error = nil
    textView.resignFirstResponder()
    Self.unmount(window)
    store.close()
    return directory
  }

  func settle(ticks: Int = 5) {
    Self.settle(window, ticks: ticks)
  }

  func settleAsync(ticks: Int = 5) async {
    for _ in 0..<ticks {
      window.layoutIfNeeded()
      try? await Task.sleep(for: .milliseconds(15))
    }
    window.layoutIfNeeded()
  }

  static func mount<V: View>(
    _ rootView: V,
    levelOffset: CGFloat = 1
  ) throws -> (window: UIWindow, host: UIHostingController<V>, textView: UITextView) {
    let host = UIHostingController(rootView: rootView)
    let window: UIWindow
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window = UIWindow(windowScene: scene)
    } else {
      window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    }
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.windowLevel = .normal + levelOffset
    window.rootViewController = host
    window.makeKeyAndVisible()

    var found: UITextView?
    for _ in 0..<25 {
      window.layoutIfNeeded()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
      if let view = findDocumentTextView(in: host.view) {
        found = view
        break
      }
    }
    guard let textView = found else {
      unmount(window)
      throw NSError(
        domain: "EditorFixture",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Could not locate DocumentTextView in mounted view"])
    }
    return (window, host, textView)
  }

  static func unmount(_ window: UIWindow) {
    window.isHidden = true
    window.rootViewController = nil
    settle(window, ticks: 2)
  }

  static func settle(_ window: UIWindow, ticks: Int = 5) {
    for _ in 0..<ticks {
      window.layoutIfNeeded()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
    }
  }

  func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      window.layoutIfNeeded()
      if condition() { return true }
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
    }
    window.layoutIfNeeded()
    return condition()
  }

  func focusEditor() {
    controller.documentFocused = true
    textView.becomeFirstResponder()
    settle()
    XCTAssertTrue(textView.isFirstResponder, "DocumentTextView failed to become first responder")
  }

  func placeCaret(at utf16Location: Int) {
    select(NSRange(location: utf16Location, length: 0))
  }

  func select(_ range: NSRange) {
    textView.selectedRange = range
    settle()
  }

  func type(_ string: String) {
    textView.insertText(string)
    settle()
  }

  func backspace() {
    textView.deleteBackward()
    settle()
  }

  func expectFailure(
    _ action: () -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertNil(store.error, "Expected clean error state before action", file: file, line: line)
    action()
    XCTAssertNotNil(store.error, "Expected action to record an error", file: file, line: line)
    store.error = nil
    settle()
  }

  /// Commits a complete replacement directly in the store and waits for DocumentTextView to sync.
  func commitText(_ text: String) {
    let edit = Edit.between(store.book.text, text)
    if !edit.removed.isEmpty || !edit.inserted.isEmpty {
      XCTAssertTrue(store.commit([edit], base: store.book.head, origin: .writer))
    }
    settle()
    placeCaret(at: text.utf16.count)
  }

  func setWriterWriteFailureEnabled(_ enabled: Bool) throws {
    var rawDB: OpaquePointer?
    guard sqlite3_open(databaseURL.path, &rawDB) == SQLITE_OK, let rawDB else {
      throw NSError(
        domain: "EditorFixture",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Failed to open test SQLite DB"])
    }
    defer { sqlite3_close(rawDB) }
    let sql =
      enabled
      ? """
      CREATE TRIGGER IF NOT EXISTS fail_revision_insert
      BEFORE INSERT ON revisions
      WHEN NEW.origin = 'writer'
      BEGIN
        SELECT RAISE(ABORT, 'simulated write failure');
      END;
      """
      : "DROP TRIGGER IF EXISTS fail_revision_insert;"
    guard sqlite3_exec(rawDB, sql, nil, nil, nil) == SQLITE_OK else {
      let message = String(cString: sqlite3_errmsg(rawDB))
      throw NSError(
        domain: "EditorFixture",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "SQLite trigger update failed: \(message)"])
    }
  }

  func assertConsistent(
    text expectedText: String,
    selection expectedSelection: NSRange,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let actualViewText = textView.text ?? ""
    XCTAssertTrue(
      actualViewText.utf8.elementsEqual(expectedText.utf8),
      "UITextView text mismatch: expected \(expectedText.debugDescription), got \(actualViewText.debugDescription)",
      file: file,
      line: line)
    XCTAssertTrue(
      store.book.text.utf8.elementsEqual(expectedText.utf8),
      "Notebook text mismatch: expected \(expectedText.debugDescription), got \(store.book.text.debugDescription)",
      file: file,
      line: line)
    XCTAssertEqual(
      textView.selectedRange, expectedSelection,
      "UITextView selectedRange mismatch", file: file, line: line)
    XCTAssertEqual(
      controller.assistantSelectionRange(in: store), expectedSelection,
      "Assistant selection mismatch", file: file, line: line)
    XCTAssertNil(
      textView.markedTextRange,
      "Expected no active markedTextRange", file: file, line: line)
  }

  func findAssistantInputView() -> UIView? {
    Self.findView(in: hostController.view) { view in
      if view is UITextField { return true }
      if let textView = view as? UITextView, textView !== self.textView, textView.isEditable {
        return true
      }
      return false
    }
  }

  func hasToolbarButton(labeled label: String) -> Bool {
    findBarButtonItem(labeled: label) != nil
  }

  @discardableResult
  func tapToolbarButton(labeled label: String) -> Bool {
    guard let item = findBarButtonItem(labeled: label) else { return false }
    if let primaryAction = item.primaryAction {
      let proxy = UIButton(primaryAction: primaryAction)
      proxy.sendActions(for: .primaryActionTriggered)
      return true
    }
    if let action = item.action {
      return UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
    }
    return false
  }

  private func findBarButtonItem(labeled label: String) -> UIBarButtonItem? {
    guard
      let navBar = Self.findView(in: hostController.view, matching: { $0 is UINavigationBar })
        as? UINavigationBar,
      let navItem = navBar.topItem
    else {
      return nil
    }
    let items =
      (navItem.leftBarButtonItems ?? [])
      + (navItem.rightBarButtonItems ?? [])
      + (navItem.leadingItemGroups + navItem.trailingItemGroups).flatMap(\.barButtonItems)
    return items.first {
      $0.accessibilityLabel == label || $0.title == label || $0.primaryAction?.title == label
    }
  }

  func findConversationScrollView() -> UIScrollView? {
    Self.findView(in: hostController.view) { view in
      if let scrollView = view as? UIScrollView, !(scrollView is UITextView) {
        return scrollView.contentSize.height > scrollView.bounds.height
      }
      return false
    } as? UIScrollView
  }

  private static func findView(in root: UIView?, matching predicate: (UIView) -> Bool) -> UIView? {
    guard let root else { return nil }
    if predicate(root) { return root }
    for subview in root.subviews {
      if let found = findView(in: subview, matching: predicate) {
        return found
      }
    }
    return nil
  }

  private static func findDocumentTextView(in root: UIView?) -> UITextView? {
    guard let root else { return nil }
    if let textView = root as? UITextView, textView.accessibilityLabel == "Document" {
      return textView
    }
    for subview in root.subviews {
      if let found = findDocumentTextView(in: subview) {
        return found
      }
    }
    return nil
  }
}
