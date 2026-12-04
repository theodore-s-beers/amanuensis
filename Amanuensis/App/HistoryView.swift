import SwiftUI

struct HistoryView: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var store: EditorStore

  var body: some View {
    NavigationStack {
      List(store.book.revisions.reversed()) { revision in
        NavigationLink {
          ScrollView {
            VStack(alignment: .leading, spacing: 16) {
              Text(revision.date.formatted()).font(.caption)
              if let content = try? store.book.content(at: revision.id) {
                Text(content.isEmpty ? "Empty document" : content)
                  .textSelection(.enabled)
                Button("Restore this version") {
                  if store.update({ try $0.restore(revision.id) }) { dismiss() }
                }.disabled(content.utf8.elementsEqual(store.book.text.utf8))
              } else {
                Text("This revision could not be reconstructed.")
              }
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
          }.navigationTitle("Preview")
        } label: {
          VStack(alignment: .leading) {
            Text(revision.parent == nil ? "New document" : revision.origin.rawValue.capitalized)
            Text(revision.date.formatted()).font(.caption).foregroundStyle(.secondary)
          }
          if revision.id == store.book.head {
            Image(systemName: "checkmark").accessibilityLabel("Current")
          }
        }
      }
      .navigationTitle("Revision history")
      .toolbar { Button("Done") { dismiss() } }
    }
  }
}
