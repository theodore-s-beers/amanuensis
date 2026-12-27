import SwiftUI
import UIKit

/// Renders an assistant reply's Markdown blocks in the Solarized Light palette without
/// third-party dependencies. Conforms to `Equatable` and caches parsed/styled blocks so
/// unrelated document keystrokes do not re-parse conversation history.
struct MarkdownMessageView: View, Equatable {
  let text: String

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.text == rhs.text
  }

  var body: some View {
    let blocks = MarkdownRenderCache.shared.blocks(for: text)
    if blocks.isEmpty {
      Text(text)
        .foregroundStyle(Theme.primaryText)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    } else {
      MarkdownBlockStack(blocks: blocks, spacing: 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

/// Compact one-tap copy button with brief checkmark confirmation.
/// Kept as a standalone view so toggling its confirmation state never re-renders parent views.
private struct CopyTextButton: View {
  let text: String
  let accessibilityLabel: String

  @State private var copied = false
  @State private var resetTask: Task<Void, Never>?

  var body: some View {
    Button {
      UIPasteboard.general.string = text
      copied = true
      resetTask?.cancel()
      resetTask = Task { @MainActor in
        try? await Task.sleep(for: .seconds(1.5))
        guard !Task.isCancelled else { return }
        copied = false
      }
    } label: {
      Image(systemName: copied ? "checkmark" : "doc.on.doc")
        .font(.caption2.weight(.medium))
        .foregroundStyle(copied ? Theme.green : Theme.tertiaryText)
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(copied ? "Copied" : accessibilityLabel)
    .onDisappear {
      resetTask?.cancel()
    }
  }
}

// MARK: - Cached Styled Blocks

private struct RenderedListItem: Identifiable {
  let id: Int
  let ordinal: Int?
  let blocks: [RenderedBlock]
}

private struct RenderedBlock: Identifiable {
  enum Kind {
    case heading(level: Int, attributed: AttributedString)
    case paragraph(AttributedString)
    case codeBlock(language: String?, code: String)
    case blockquote([RenderedBlock])
    case list(ordered: Bool, items: [RenderedListItem])
    case table(
      headers: [AttributedString],
      alignments: [MarkdownBlocks.TableAlignment],
      rows: [[AttributedString]])
    case thematicBreak
  }

  let id: Int
  let kind: Kind
}

@MainActor
private final class MarkdownRenderCache {
  static let shared = MarkdownRenderCache()

  private final class Box {
    let blocks: [RenderedBlock]
    init(_ blocks: [RenderedBlock]) { self.blocks = blocks }
  }

  private let cache: NSCache<NSString, Box> = {
    let cache = NSCache<NSString, Box>()
    cache.countLimit = 128
    cache.totalCostLimit = 2 * 1024 * 1024
    return cache
  }()

  func blocks(for text: String) -> [RenderedBlock] {
    let key = text as NSString
    if let cached = cache.object(forKey: key) {
      return cached.blocks
    }
    let parsed = MarkdownBlocks.parse(text)
    let rendered = render(parsed)
    cache.setObject(Box(rendered), forKey: key, cost: max(1, text.utf8.count))
    return rendered
  }

  private func render(_ blocks: [MarkdownBlocks.Block]) -> [RenderedBlock] {
    blocks.enumerated().map { index, block in
      let kind: RenderedBlock.Kind
      switch block {
      case .heading(let level, let text):
        kind = .heading(level: level, attributed: styledInline(text))
      case .paragraph(let text):
        kind = .paragraph(styledInline(text))
      case .codeBlock(let language, let code):
        kind = .codeBlock(language: language, code: code)
      case .blockquote(let inner):
        kind = .blockquote(render(inner))
      case .list(let ordered, let items):
        let renderedItems = items.enumerated().map { itemIndex, item in
          RenderedListItem(id: itemIndex, ordinal: item.ordinal, blocks: render(item.blocks))
        }
        kind = .list(ordered: ordered, items: renderedItems)
      case .table(let headers, let alignments, let rows):
        kind = .table(
          headers: headers.map { styledInline($0) },
          alignments: alignments,
          rows: rows.map { $0.map { styledInline($0) } })
      case .thematicBreak:
        kind = .thematicBreak
      }
      return RenderedBlock(id: index, kind: kind)
    }
  }

  private func styledInline(_ text: String) -> AttributedString {
    var attributed = MarkdownBlocks.inlineAttributedString(text)
    for run in attributed.runs {
      if run.inlinePresentationIntent?.contains(.code) == true {
        attributed[run.range].font = .system(.callout, design: .monospaced)
        attributed[run.range].backgroundColor = Theme.surface
      }
    }
    return attributed
  }
}

// MARK: - Block Views

private struct MarkdownBlockStack: View {
  let blocks: [RenderedBlock]
  let spacing: CGFloat
  var textColor: Color = Theme.primaryText

  var body: some View {
    VStack(alignment: .leading, spacing: spacing) {
      ForEach(blocks) { block in
        blockView(block)
      }
    }
  }

  @ViewBuilder
  private func blockView(_ block: RenderedBlock) -> some View {
    switch block.kind {
    case .heading(let level, let attributed):
      Text(attributed)
        .font(headingFont(for: level))
        .foregroundStyle(textColor)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, block.id == 0 ? 0 : 4)

    case .paragraph(let attributed):
      Text(attributed)
        .font(.body)
        .foregroundStyle(textColor)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)

    case .codeBlock(let language, let code):
      MarkdownCodeBlockView(language: language, code: code)

    case .blockquote(let inner):
      MarkdownBlockStack(blocks: inner, spacing: 6, textColor: Theme.secondaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 12)
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
          RoundedRectangle(cornerRadius: 1.5)
            .fill(Theme.accent.opacity(0.45))
            .frame(width: 3)
        }

    case .list(let ordered, let items):
      VStack(alignment: .leading, spacing: 5) {
        ForEach(items) { item in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(ordered ? "\(item.ordinal ?? (item.id + 1))." : "•")
              .font(ordered ? .callout.monospacedDigit() : .body.weight(.semibold))
              .foregroundStyle(Theme.secondaryText)
              .frame(minWidth: ordered ? 20 : 12, alignment: ordered ? .trailing : .center)
            MarkdownBlockStack(blocks: item.blocks, spacing: 4, textColor: textColor)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }

    case .table(let headers, let alignments, let rows):
      MarkdownTableView(headers: headers, alignments: alignments, rows: rows)

    case .thematicBreak:
      Rectangle()
        .fill(Theme.border)
        .frame(height: 1)
        .padding(.vertical, 4)
    }
  }

  private func headingFont(for level: Int) -> Font {
    switch level {
    case 1: return .title3.bold()
    case 2: return .headline
    case 3: return .subheadline.weight(.semibold)
    default: return .callout.weight(.semibold)
    }
  }
}

private struct MarkdownCodeBlockView: View {
  let language: String?
  let code: String

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(language?.isEmpty == false ? language! : "Code")
          .font(.caption2.monospaced())
          .foregroundStyle(Theme.secondaryText)
        Spacer()
        CopyTextButton(text: code, accessibilityLabel: "Copy code block")
      }
      .padding(.leading, 10)
      .padding(.trailing, 4)
      .padding(.vertical, 3)
      .background(Theme.border.opacity(0.25))

      Text(code)
        .font(.system(.footnote, design: .monospaced))
        .foregroundStyle(Theme.primaryText)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }
    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(Theme.border, lineWidth: 1)
    )
  }
}

private struct MarkdownTableView: View {
  let headers: [AttributedString]
  let alignments: [MarkdownBlocks.TableAlignment]
  let rows: [[AttributedString]]

  var body: some View {
    if headers.count <= 3 {
      tableGrid(minColumnWidth: nil)
    } else {
      ScrollView(.horizontal, showsIndicators: true) {
        tableGrid(minColumnWidth: 100)
      }
    }
  }

  private func tableGrid(minColumnWidth: CGFloat?) -> some View {
    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 0, verticalSpacing: 0) {
      GridRow {
        ForEach(headers.indices, id: \.self) { col in
          tableCell(
            headers[col],
            alignment: columnAlignment(col),
            isHeader: true,
            minWidth: minColumnWidth)
        }
      }
      .background(Theme.surface)

      ForEach(rows.indices, id: \.self) { rowIndex in
        Rectangle()
          .fill(Theme.border)
          .frame(height: 1)
          .gridCellUnsizedAxes(.horizontal)
        GridRow {
          ForEach(headers.indices, id: \.self) { col in
            let cell = col < rows[rowIndex].count ? rows[rowIndex][col] : AttributedString("")
            tableCell(
              cell,
              alignment: columnAlignment(col),
              isHeader: false,
              minWidth: minColumnWidth)
          }
        }
        .background(rowIndex.isMultiple(of: 2) ? Theme.background : Theme.surface.opacity(0.45))
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(Theme.border, lineWidth: 1)
    )
  }

  private func tableCell(
    _ content: AttributedString,
    alignment: Alignment,
    isHeader: Bool,
    minWidth: CGFloat?
  ) -> some View {
    Text(content)
      .font(isHeader ? .caption.weight(.semibold) : .caption)
      .foregroundStyle(Theme.primaryText)
      .multilineTextAlignment(textAlignment(for: alignment))
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(minWidth: minWidth, maxWidth: .infinity, alignment: alignment)
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
  }

  private func columnAlignment(_ index: Int) -> Alignment {
    guard index < alignments.count else { return .leading }
    switch alignments[index] {
    case .leading: return .leading
    case .center: return .center
    case .trailing: return .trailing
    }
  }

  private func textAlignment(for alignment: Alignment) -> TextAlignment {
    switch alignment {
    case .center: return .center
    case .trailing: return .trailing
    default: return .leading
    }
  }
}
