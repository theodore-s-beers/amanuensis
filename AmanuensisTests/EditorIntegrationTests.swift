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
    fixture.commitText("hello ")
    fixture.placeCaret(at: 6)
    let revisionsBefore = fixture.store.book.revisions.count

    // Multiple marked-text updates at the end of the document lengthen it without creating
    // intermediate revisions.
    fixture.textView.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0))
    fixture.textView.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0))
    fixture.textView.setMarkedText("漢", selectedRange: NSRange(location: 1, length: 0))
    fixture.settle()
    XCTAssertEqual(fixture.store.book.revisions.count, revisionsBefore)
    XCTAssertEqual(fixture.store.book.text, "hello ")

    // Dismissing focus via the bound focus state (Done button / switching to Assistant)
    // must commit the composition exactly once and keep the caret after "漢" (offset 7, not 6).
    fixture.controller.documentFocused = false
    fixture.settle()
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

  // MARK: - 5. Unicode grapheme safety & editor/assistant selection agreement

  func testUnicodeRestoreAndCaretSelectionAgreement() throws {
    fixture.focusEditor()

    // 1) Restoring history where the old UTF-16 offset splits a surrogate pair must snap cleanly.
    fixture.commitText("🚀🚀🚀🚀🚀")
    let rocketsRevision = fixture.store.book.head
    fixture.commitText("abcdefghij")
    fixture.placeCaret(at: 3)  // Offset 3 would land inside the second rocket's surrogate pair.

    XCTAssertTrue(fixture.store.restore(rocketsRevision))
    fixture.settle()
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
    fixture.settle()
    fixture.assertConsistent(text: "A🇺🇸B", selection: NSRange(location: 1, length: 0))

    var runner = AgentToolRunner(
      book: fixture.store.book,
      selection: fixture.controller.assistantSelectionRange(in: fixture.store))
    let toolOutput = runner.execute(
      name: "propose_edits",
      argumentsJSON: """
        {"edits":[{"old_text":"","new_text":"X","insert_at":"after_selection"}]}
        """)
    XCTAssertTrue(
      toolOutput.contains("\"status\":\"staged\""), "Unexpected tool output: \(toolOutput)")
    let flagInsertProposal = try XCTUnwrap(runner.stagedProposal)
    XCTAssertTrue(fixture.controller.applyProposal(flagInsertProposal, in: fixture.store))
    fixture.settle()
    XCTAssertEqual(fixture.store.book.text, "AX🇺🇸B")
    XCTAssertEqual(fixture.textView.text, "AX🇺🇸B")

    // 3) Undo and redo restore actual pre-edit and post-edit carets, including replacements
    // whose minimal diff is smaller than the replaced word (cat -> bat) and repeated chars.
    fixture.commitText("The cat sat")
    fixture.select(NSRange(location: 4, length: 3))
    fixture.type("bat")
    fixture.assertConsistent(text: "The bat sat", selection: NSRange(location: 7, length: 0))

    fixture.controller.performUndo(in: fixture.store)
    fixture.settle()
    fixture.assertConsistent(text: "The cat sat", selection: NSRange(location: 4, length: 0))

    fixture.controller.performRedo(in: fixture.store)
    fixture.settle()
    fixture.assertConsistent(text: "The bat sat", selection: NSRange(location: 7, length: 0))

    fixture.commitText("aaaa")
    fixture.placeCaret(at: 1)
    fixture.type("a")
    fixture.assertConsistent(text: "aaaaa", selection: NSRange(location: 2, length: 0))

    fixture.controller.performUndo(in: fixture.store)
    fixture.settle()
    fixture.assertConsistent(text: "aaaa", selection: NSRange(location: 1, length: 0))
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
    hostController = UIHostingController(rootView: Workspace(store: store, editor: controller))
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window = UIWindow(windowScene: scene)
    } else {
      window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    }
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.windowLevel = .normal + 1
    window.rootViewController = hostController
    window.makeKeyAndVisible()

    var found: UITextView?
    for _ in 0..<25 {
      window.layoutIfNeeded()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
      if let view = Self.findDocumentTextView(in: hostController.view) {
        found = view
        break
      }
    }
    guard let textView = found else {
      throw NSError(
        domain: "EditorFixture",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Could not locate DocumentTextView in Workspace"])
    }
    self.textView = textView
    settle()
  }

  func detach() -> URL {
    store.error = nil
    textView.resignFirstResponder()
    window.isHidden = true
    window.rootViewController = nil
    settle(ticks: 2)
    store.close()
    return directory
  }

  func settle(ticks: Int = 5) {
    for _ in 0..<ticks {
      window.layoutIfNeeded()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
    }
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
