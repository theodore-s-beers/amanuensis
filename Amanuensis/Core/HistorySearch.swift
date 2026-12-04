import Foundation

enum HistorySearch {
  static func recoverLine(containing phrase: String, in book: Notebook) throws -> Message {
    if !phrase.isEmpty {
      for revision in book.revisions.reversed() {
        let prior = try book.content(at: revision.id)
        if let line = prior.components(separatedBy: "\n").first(where: {
          $0.localizedCaseInsensitiveContains(phrase)
        }) {
          let separator = book.text.isEmpty || book.text.hasSuffix("\n") ? "" : "\n"
          let edit = Edit(offset: book.text.utf8.count, removed: "", inserted: separator + line)
          return Message(
            fromWriter: false,
            text: "Found in the revision from \(revision.date.formatted()). Append this line?",
            proposal: Proposal(base: book.head, edit: edit))
        }
      }
    }
    return Message(fromWriter: false, text: "No recorded line matches “\(phrase)”.")
  }
}
