import Foundation
import Testing

@testable import AmanuensisCore

struct NotebookTests {
  @Test func testExactUnicodeRoundTrips() throws {
    let samples = ["", "a", "é", "e\u{301}", "🇺🇳 👩🏽‍💻", "\r\n\0", "नमस्ते"]
    for a in samples {
      for b in samples {
        let edit = Edit.between(a, b)
        #expect(Array(try edit.apply(to: a).utf8) == Array(b.utf8))
        #expect(Array(try edit.inverse.apply(to: b).utf8) == Array(a.utf8))
      }
    }
  }

  @Test func testInvalidTransactionAndStaleProposal() throws {
    var book = Notebook()
    let base = book.head
    try book.commit([.between("", "é")], base: base, origin: .writer)
    let saved = book.head
    #expect(throws: NotebookError.self) {
      try book.commit([.between("é", "abc")], base: base, origin: .assistant)
    }
    #expect(throws: NotebookError.self) {
      try book.commit(
        [.between("é", "aé"), Edit(offset: 2, removed: "", inserted: "x")], base: saved,
        origin: .assistant)
    }
    #expect(book.head == saved)
    #expect(book.text == "é")
  }

  @Test func testBranchesRecoveryAndReload() throws {
    var book = Notebook()
    let root = book.head
    try book.commit([.between("", "Lost line")], base: root, origin: .writer)
    let old = book.head
    try book.checkout(root)
    try book.commit([.between("", "New line")], base: root, origin: .writer)
    let alternate = book.head
    let reply = try HistorySearch.recoverLine(containing: "lost", in: book)
    let proposal = try #require(reply.proposal)
    try book.commit([proposal.edit], base: proposal.base, origin: .assistant)
    #expect(book.text == "New line\nLost line")
    let beforeRestore = book.head
    try book.restore(old)
    #expect(book.current.parent == beforeRestore)
    book.messages.append(reply)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = NotebookFile(url: directory.appendingPathComponent("book.json"))
    try file.save(book)
    let loaded = try file.load()
    #expect(loaded.head == book.head)
    #expect(loaded.text == "Lost line")
    #expect(try loaded.content(at: alternate) == "New line")
    #expect(loaded.messages.first?.proposal?.base == alternate)
  }
}
