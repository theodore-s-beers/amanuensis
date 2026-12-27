import Foundation

/// Lightweight, zero-dependency block-level Markdown parser for assistant replies.
/// Inline formatting (bold, italic, inline code, links, strikethrough) is rendered
/// per block via Foundation's `AttributedString(markdown:options:)`.
enum MarkdownBlocks {
  enum TableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
  }

  struct ListItem: Equatable, Sendable {
    let ordinal: Int?
    let blocks: [Block]
  }

  indirect enum Block: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String?, code: String)
    case blockquote([Block])
    case list(ordered: Bool, items: [ListItem])
    case table(headers: [String], alignments: [TableAlignment], rows: [[String]])
    case thematicBreak
  }

  private static let maxNestingDepth = 8
  private static let maxTableColumns = 16
  private static let maxTableCells = 400

  static func parse(_ source: String) -> [Block] {
    guard !source.isEmpty else { return [] }
    let normalized =
      source
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    return parseLines(lines[...], depth: 0)
  }

  /// Strips block-level Markdown punctuation for single-line UI previews (such as the peek strip).
  static func plainTextPreview(_ source: String, maxCharacters: Int = 100) -> String {
    let sampleLimit = max(256, maxCharacters * 4)
    let sample = source.count > sampleLimit ? String(source.prefix(sampleLimit)) : source
    let blocks = parse(sample)
    var pieces: [String] = []
    collectPlainText(from: blocks, into: &pieces, limit: maxCharacters + 20)
    let joined = pieces.joined(separator: " ")
    var result = ""
    result.reserveCapacity(min(joined.count, maxCharacters))
    var sawSpace = false
    for ch in joined {
      if ch.isNewline || ch.isWhitespace {
        if !result.isEmpty { sawSpace = true }
      } else {
        if sawSpace {
          result.append(" ")
          sawSpace = false
        }
        result.append(ch)
        if result.count >= maxCharacters { break }
      }
    }
    return result
  }

  // MARK: - Block Parser

  private static func parseLines(_ lines: ArraySlice<String>, depth: Int) -> [Block] {
    var blocks: [Block] = []
    var index = lines.startIndex

    while index < lines.endIndex {
      let line = lines[index]
      if isBlank(line) {
        index += 1
        continue
      }

      if let fence = parseFenceOpen(line) {
        let (block, nextIndex) = consumeFencedCode(lines, from: index, fence: fence)
        blocks.append(block)
        index = nextIndex
        continue
      }

      if let heading = parseHeading(line) {
        blocks.append(heading)
        index += 1
        continue
      }

      if isThematicBreak(line) {
        blocks.append(.thematicBreak)
        index += 1
        continue
      }

      if depth < maxNestingDepth, isBlockquoteLine(line) {
        let (block, nextIndex) = consumeBlockquote(lines, from: index, depth: depth)
        blocks.append(block)
        index = nextIndex
        continue
      }

      if depth < maxNestingDepth, let marker = parseListMarker(line) {
        let (block, nextIndex) = consumeList(
          lines, from: index, ordered: marker.ordered, delimiter: marker.delimiter, depth: depth)
        blocks.append(block)
        index = nextIndex
        continue
      }

      if let (tableBlock, nextIndex) = tryConsumeTable(lines, from: index) {
        blocks.append(tableBlock)
        index = nextIndex
        continue
      }

      // Paragraph: gather lines until blank line or interrupting block starter.
      var paragraphLines: [String] = [trimLeadingSpaces(line)]
      index += 1
      while index < lines.endIndex {
        let next = lines[index]
        if isBlank(next)
          || parseFenceOpen(next) != nil
          || parseHeading(next) != nil
          || isThematicBreak(next)
          || (depth < maxNestingDepth && isBlockquoteLine(next))
          || (depth < maxNestingDepth
            && parseListMarker(next).map(canInterruptParagraph) == true)
          || startsTable(lines, at: index)
        {
          break
        }
        paragraphLines.append(trimLeadingSpaces(next))
        index += 1
      }
      blocks.append(.paragraph(paragraphLines.joined(separator: "\n")))
    }

    return blocks
  }

  // MARK: - Fenced Code Blocks

  private struct FenceOpening {
    let character: Character
    let length: Int
    let indent: Int
    let language: String?
  }

  private static func parseFenceOpen(_ line: String) -> FenceOpening? {
    let (indent, rest) = countLeadingSpacesUpToThree(line)
    guard let indent else { return nil }
    guard let first = rest.first, first == "`" || first == "~" else { return nil }
    var cursor = rest.startIndex
    var count = 0
    while cursor < rest.endIndex, rest[cursor] == first {
      count += 1
      cursor = rest.index(after: cursor)
    }
    guard count >= 3 else { return nil }
    let info = String(rest[cursor...]).trimmingCharacters(in: .whitespaces)
    if first == "`", info.contains("`") {
      // Inline code span like ```foo```, not a fenced block.
      return nil
    }
    let language = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
    return FenceOpening(character: first, length: count, indent: indent, language: language)
  }

  private static func isFenceClose(_ line: String, matching fence: FenceOpening) -> Bool {
    guard let rest = stripUpToThreeLeadingSpaces(line) else { return false }
    var cursor = rest.startIndex
    var count = 0
    while cursor < rest.endIndex, rest[cursor] == fence.character {
      count += 1
      cursor = rest.index(after: cursor)
    }
    guard count >= fence.length else { return false }
    return rest[cursor...].allSatisfy { $0 == " " || $0 == "\t" }
  }

  private static func consumeFencedCode(
    _ lines: ArraySlice<String>,
    from start: Int,
    fence: FenceOpening
  ) -> (Block, Int) {
    var codeLines: [String] = []
    var index = start + 1
    while index < lines.endIndex {
      let line = lines[index]
      if isFenceClose(line, matching: fence) {
        index += 1
        break
      }
      codeLines.append(stripLeadingSpaces(line, upTo: fence.indent))
      index += 1
    }
    return (.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")), index)
  }

  private static func stripLeadingSpaces(_ line: String, upTo maxSpaces: Int) -> String {
    guard maxSpaces > 0 else { return line }
    var cursor = line.startIndex
    var removed = 0
    while cursor < line.endIndex, removed < maxSpaces, line[cursor] == " " {
      cursor = line.index(after: cursor)
      removed += 1
    }
    return String(line[cursor...])
  }

  // MARK: - Headings & Thematic Breaks

  private static func parseHeading(_ line: String) -> Block? {
    guard let rest = stripUpToThreeLeadingSpaces(line) else { return nil }
    var cursor = rest.startIndex
    var level = 0
    while cursor < rest.endIndex, rest[cursor] == "#", level < 7 {
      level += 1
      cursor = rest.index(after: cursor)
    }
    guard (1...6).contains(level) else { return nil }
    if cursor < rest.endIndex, rest[cursor] != " ", rest[cursor] != "\t" {
      return nil
    }
    var content = String(rest[cursor...]).trimmingCharacters(in: .whitespaces)
    // Strip optional closing ATX hashes when preceded by whitespace (or entire line is hashes).
    if content.hasSuffix("#") {
      let withoutTrailingHashes = content.reversed().drop(while: { $0 == "#" })
      let remainder = String(withoutTrailingHashes.reversed())
      if remainder.isEmpty || remainder.last == " " || remainder.last == "\t" {
        content = remainder.trimmingCharacters(in: .whitespaces)
      }
    }
    guard !content.isEmpty else { return nil }
    return .heading(level: level, text: content)
  }

  private static func isThematicBreak(_ line: String) -> Bool {
    guard let rest = stripUpToThreeLeadingSpaces(line) else { return false }
    guard let marker = rest.first, marker == "-" || marker == "*" || marker == "_" else {
      return false
    }
    var count = 0
    for ch in rest {
      if ch == marker {
        count += 1
      } else if ch != " " && ch != "\t" {
        return false
      }
    }
    return count >= 3
  }

  // MARK: - Blockquotes

  private static func isBlockquoteLine(_ line: String) -> Bool {
    guard let rest = stripUpToThreeLeadingSpaces(line) else { return false }
    return rest.first == ">"
  }

  private static func stripBlockquotePrefix(_ line: String) -> String {
    guard let rest = stripUpToThreeLeadingSpaces(line), rest.first == ">" else {
      return line
    }
    var after = rest.index(after: rest.startIndex)
    if after < rest.endIndex, rest[after] == " " {
      after = rest.index(after: after)
    }
    return String(rest[after...])
  }

  private static func consumeBlockquote(
    _ lines: ArraySlice<String>,
    from start: Int,
    depth: Int
  ) -> (Block, Int) {
    var innerLines: [String] = []
    var index = start
    while index < lines.endIndex, isBlockquoteLine(lines[index]) {
      innerLines.append(stripBlockquotePrefix(lines[index]))
      index += 1
    }
    let nested = parseLines(innerLines[...], depth: depth + 1)
    return (.blockquote(nested), index)
  }

  // MARK: - Lists

  private struct ListMarker {
    let ordered: Bool
    let delimiter: Character
    let ordinal: Int?
    let contentIndent: Int
    let content: String
  }

  private static func parseListMarker(_ line: String) -> ListMarker? {
    // Reject thematic breaks like "- - -" or "* * *".
    if isThematicBreak(line) { return nil }

    let (leadingSpaces, rest) = countLeadingSpacesUpToThree(line)
    guard let leadingSpaces else { return nil }
    guard let first = rest.first else { return nil }

    if first == "-" || first == "*" || first == "+" {
      let afterMarker = rest.index(after: rest.startIndex)
      guard afterMarker < rest.endIndex, rest[afterMarker] == " " || rest[afterMarker] == "\t"
      else {
        return nil
      }
      var contentStart = rest.index(after: afterMarker)
      while contentStart < rest.endIndex, rest[contentStart] == " " || rest[contentStart] == "\t" {
        contentStart = rest.index(after: contentStart)
      }
      return ListMarker(
        ordered: false,
        delimiter: first,
        ordinal: nil,
        contentIndent: leadingSpaces + 2,
        content: String(rest[contentStart...]))
    }

    if first.isASCII && first.isNumber {
      var cursor = rest.startIndex
      var digits = 0
      while cursor < rest.endIndex, rest[cursor].isASCII && rest[cursor].isNumber, digits < 9 {
        digits += 1
        cursor = rest.index(after: cursor)
      }
      guard digits > 0, cursor < rest.endIndex, rest[cursor] == "." || rest[cursor] == ")" else {
        return nil
      }
      let delimiter = rest[cursor]
      let numberText = String(rest[rest.startIndex..<cursor])
      let afterPunct = rest.index(after: cursor)
      guard afterPunct < rest.endIndex, rest[afterPunct] == " " || rest[afterPunct] == "\t" else {
        return nil
      }
      var contentStart = rest.index(after: afterPunct)
      while contentStart < rest.endIndex, rest[contentStart] == " " || rest[contentStart] == "\t" {
        contentStart = rest.index(after: contentStart)
      }
      return ListMarker(
        ordered: true,
        delimiter: delimiter,
        ordinal: Int(numberText),
        contentIndent: leadingSpaces + digits + 2,
        content: String(rest[contentStart...]))
    }

    return nil
  }

  private static func canInterruptParagraph(_ marker: ListMarker) -> Bool {
    guard !marker.content.trimmingCharacters(in: .whitespaces).isEmpty else {
      return false
    }
    return !marker.ordered || marker.ordinal == 1
  }

  private static func consumeList(
    _ lines: ArraySlice<String>,
    from start: Int,
    ordered: Bool,
    delimiter: Character,
    depth: Int
  ) -> (Block, Int) {
    var items: [ListItem] = []
    var index = start
    var startOrdinal: Int?

    while index < lines.endIndex {
      guard let marker = parseListMarker(lines[index]),
        marker.ordered == ordered,
        marker.delimiter == delimiter
      else {
        break
      }
      if ordered, startOrdinal == nil {
        startOrdinal = marker.ordinal ?? 1
      }

      var itemLines: [String] = [marker.content]
      let indent = max(2, marker.contentIndent)
      index += 1

      while index < lines.endIndex {
        let next = lines[index]
        if isBlank(next) {
          // Look ahead past consecutive blank lines to see if this item or list continues.
          var lookahead = index
          while lookahead < lines.endIndex, isBlank(lines[lookahead]) {
            lookahead += 1
          }
          guard lookahead < lines.endIndex else {
            index = lookahead
            break
          }
          if leadingIndentationWidth(lines[lookahead]) >= indent {
            itemLines.append(contentsOf: repeatElement("", count: lookahead - index))
            index = lookahead
            continue
          }
          index = lookahead
          break
        }

        if leadingIndentationWidth(next) >= indent {
          itemLines.append(stripLeadingIndentation(next, upTo: indent))
          index += 1
          continue
        }

        if let nextMarker = parseListMarker(next),
          nextMarker.ordered == ordered || canInterruptParagraph(nextMarker)
        {
          break
        }
        if parseFenceOpen(next) != nil
          || parseHeading(next) != nil
          || isThematicBreak(next)
          || isBlockquoteLine(next)
          || startsTable(lines, at: index)
        {
          break
        }

        // Lazy continuation line belonging to the current item's paragraph.
        itemLines.append(trimLeadingSpaces(next))
        index += 1
      }

      let itemBlocks = parseLines(itemLines[...], depth: depth + 1)
      let ordinal = ordered ? (startOrdinal ?? 1) + items.count : nil
      items.append(ListItem(ordinal: ordinal, blocks: itemBlocks))
    }

    return (.list(ordered: ordered, items: items), index)
  }

  // MARK: - GFM Pipe Tables

  private static func parseTableHeader(
    _ lines: ArraySlice<String>,
    at index: Int
  ) -> (headers: [String], alignments: [TableAlignment])? {
    guard index + 1 < lines.endIndex else { return nil }
    guard lines[index].contains("|"), lines[index + 1].contains("|") else { return nil }
    let headers = splitTableRow(lines[index])
    guard !headers.isEmpty else { return nil }
    guard let alignments = parseTableDelimiterRow(lines[index + 1]),
      alignments.count == headers.count
    else {
      return nil
    }
    return (headers, alignments)
  }

  private static func startsTable(_ lines: ArraySlice<String>, at index: Int) -> Bool {
    parseTableHeader(lines, at: index) != nil
  }

  private static func tryConsumeTable(_ lines: ArraySlice<String>, from start: Int) -> (Block, Int)? {
    guard let (headers, alignments) = parseTableHeader(lines, at: start) else {
      return nil
    }

    var oversized = headers.count > maxTableColumns
    var rows: [[String]] = []
    var totalCells = headers.count
    var index = start + 2
    while index < lines.endIndex {
      let line = lines[index]
      if isBlank(line)
        || !line.contains("|")
        || parseFenceOpen(line) != nil
        || parseHeading(line) != nil
        || isThematicBreak(line)
        || isBlockquoteLine(line)
        || parseListMarker(line) != nil
      {
        break
      }
      if !oversized {
        totalCells += headers.count
        if totalCells > maxTableCells {
          oversized = true
          rows.removeAll()
        } else {
          var cells = splitTableRow(line)
          if cells.count < headers.count {
            cells.append(contentsOf: repeatElement("", count: headers.count - cells.count))
          } else if cells.count > headers.count {
            cells = Array(cells.prefix(headers.count))
          }
          rows.append(cells)
        }
      }
      index += 1
    }

    if oversized {
      let plain = lines[start..<index].map(trimLeadingSpaces).joined(separator: "\n")
      return (.paragraph(plain), index)
    }
    return (.table(headers: headers, alignments: alignments, rows: rows), index)
  }

  private static func splitTableRow(_ line: String) -> [String] {
    var trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("|") {
      trimmed.removeFirst()
    }
    if trimmed.hasSuffix("|"), !hasOddTrailingBackslashes(beforeLastIn: trimmed) {
      trimmed.removeLast()
    }

    var cells: [String] = []
    var current = ""
    var escaped = false
    for ch in trimmed {
      if escaped {
        if ch == "|" {
          current.append("|")
        } else {
          current.append("\\")
          current.append(ch)
        }
        escaped = false
      } else if ch == "\\" {
        escaped = true
      } else if ch == "|" {
        cells.append(current.trimmingCharacters(in: .whitespaces))
        current = ""
      } else {
        current.append(ch)
      }
    }
    if escaped {
      current.append("\\")
    }
    cells.append(current.trimmingCharacters(in: .whitespaces))
    return cells
  }

  private static func hasOddTrailingBackslashes(beforeLastIn string: String) -> Bool {
    var count = 0
    var cursor = string.index(before: string.endIndex)
    while cursor > string.startIndex {
      cursor = string.index(before: cursor)
      if string[cursor] == "\\" {
        count += 1
      } else {
        break
      }
    }
    return !count.isMultiple(of: 2)
  }

  private static func parseTableDelimiterRow(_ line: String) -> [TableAlignment]? {
    let rawCells = splitTableRow(line)
    guard !rawCells.isEmpty else { return nil }
    var alignments: [TableAlignment] = []
    alignments.reserveCapacity(rawCells.count)

    for cell in rawCells {
      guard !cell.isEmpty else { return nil }
      let startsColon = cell.hasPrefix(":")
      let endsColon = cell.hasSuffix(":")
      let innerStart = startsColon ? cell.index(after: cell.startIndex) : cell.startIndex
      let innerEnd = endsColon ? cell.index(before: cell.endIndex) : cell.endIndex
      guard innerStart < innerEnd else { return nil }
      let dashes = cell[innerStart..<innerEnd]
      guard dashes.allSatisfy({ $0 == "-" }) else { return nil }

      if startsColon && endsColon {
        alignments.append(.center)
      } else if endsColon {
        alignments.append(.trailing)
      } else {
        alignments.append(.leading)
      }
    }
    return alignments
  }

  // MARK: - Plain Text Preview Helper

  private static func collectPlainText(from blocks: [Block], into pieces: inout [String], limit: Int) {
    var length = pieces.reduce(0) { $0 + $1.count }
    for block in blocks {
      if length >= limit { return }
      switch block {
      case .heading(_, let text), .paragraph(let text):
        let plain = stripInlineMarkdown(text)
        if !plain.isEmpty {
          pieces.append(plain)
          length += plain.count
        }
      case .codeBlock(_, let code):
        if !code.isEmpty {
          pieces.append(code)
          length += code.count
        }
      case .blockquote(let inner):
        collectPlainText(from: inner, into: &pieces, limit: limit)
        length = pieces.reduce(0) { $0 + $1.count }
      case .list(_, let items):
        for item in items {
          if length >= limit { return }
          collectPlainText(from: item.blocks, into: &pieces, limit: limit)
          length = pieces.reduce(0) { $0 + $1.count }
        }
      case .table(let headers, _, let rows):
        let headerPlain = headers.map(stripInlineMarkdown).joined(separator: " ")
        if !headerPlain.isEmpty {
          pieces.append(headerPlain)
          length += headerPlain.count
        }
        if let firstRow = rows.first, length < limit {
          let rowPlain = firstRow.map(stripInlineMarkdown).joined(separator: " ")
          if !rowPlain.isEmpty {
            pieces.append(rowPlain)
            length += rowPlain.count
          }
        }
      case .thematicBreak:
        break
      }
    }
  }

  private static let allowedLinkSchemes: Set<String> = ["http", "https", "mailto"]

  /// Parses inline Markdown runs while preserving whitespace and stripping non-web/mailto link schemes.
  static func inlineAttributedString(_ text: String) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace)
    guard var attributed = try? AttributedString(markdown: text, options: options) else {
      return AttributedString(text)
    }
    var disallowedRanges: [Range<AttributedString.Index>] = []
    for run in attributed.runs {
      if let url = run.link {
        let scheme = url.scheme?.lowercased() ?? ""
        if !allowedLinkSchemes.contains(scheme) {
          disallowedRanges.append(run.range)
        }
      }
    }
    for range in disallowedRanges {
      attributed[range].link = nil
    }
    return attributed
  }

  private static func stripInlineMarkdown(_ text: String) -> String {
    String(inlineAttributedString(text).characters)
  }

  // MARK: - Whitespace Helpers

  private static func isBlank(_ line: String) -> Bool {
    line.allSatisfy { $0 == " " || $0 == "\t" }
  }

  private static func stripUpToThreeLeadingSpaces(_ line: String) -> Substring? {
    let result = countLeadingSpacesUpToThree(line)
    return result.count == nil ? nil : result.rest
  }

  private static func countLeadingSpacesUpToThree(_ line: String) -> (count: Int?, rest: Substring) {
    var cursor = line.startIndex
    var spaces = 0
    while cursor < line.endIndex, line[cursor] == " " {
      spaces += 1
      if spaces > 3 {
        return (nil, line[line.startIndex...])
      }
      cursor = line.index(after: cursor)
    }
    return (spaces, line[cursor...])
  }

  private static func trimLeadingSpaces(_ line: String) -> String {
    String(line.drop(while: { $0 == " " || $0 == "\t" }))
  }

  private static func leadingIndentationWidth(_ line: String) -> Int {
    var width = 0
    for ch in line {
      if ch == " " {
        width += 1
      } else if ch == "\t" {
        width += 4
      } else {
        break
      }
    }
    return width
  }

  private static func stripLeadingIndentation(_ line: String, upTo targetWidth: Int) -> String {
    var cursor = line.startIndex
    var removed = 0
    while cursor < line.endIndex, removed < targetWidth {
      let ch = line[cursor]
      if ch == " " {
        removed += 1
        cursor = line.index(after: cursor)
      } else if ch == "\t" {
        removed += 4
        cursor = line.index(after: cursor)
      } else {
        break
      }
    }
    return String(line[cursor...])
  }
}
