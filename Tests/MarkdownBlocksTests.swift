import Foundation
import Testing

@testable import AmanuensisCore

struct MarkdownBlocksTests {
  @Test func testHeadingsParagraphsThematicBreaksAndCRLF() {
    let source = """
      # Title\r\n\
      ## Section C# ##\r\n\
      #not-a-heading\r\n\
          # indented four spaces\r\n\
      \r\n\
      First line\r\n\
      Second line\r\n\
      * * *\r\n\
      ---
      """
    let blocks = MarkdownBlocks.parse(source)
    #expect(
      blocks == [
        .heading(level: 1, text: "Title"),
        .heading(level: 2, text: "Section C#"),
        .paragraph("#not-a-heading\n# indented four spaces"),
        .paragraph("First line\nSecond line"),
        .thematicBreak,
        .thematicBreak,
      ])
  }

  @Test func testFencedCodeBlocksNestedIndentedAndUnclosed() {
    let source = """
      Inline ```code``` stays a paragraph.

      ````markdown
      ```swift
      let x = 1
      ```
      ````

        ```python
        def greet():
            return "hi"
        ```

      ~~~python
      def unclosed():
          return "ok"
      """
    let blocks = MarkdownBlocks.parse(source)
    #expect(
      blocks == [
        .paragraph("Inline ```code``` stays a paragraph."),
        .codeBlock(language: "markdown", code: "```swift\nlet x = 1\n```"),
        .codeBlock(language: "python", code: "def greet():\n    return \"hi\""),
        .codeBlock(language: "python", code: "def unclosed():\n    return \"ok\""),
      ])
  }

  @Test func testListsNestedListsOrderedSequencingAndBlockquotes() {
    let source = """
      - First item
        - Nested bullet
        - Second nested
      - Second item

        Continuation paragraph

      1. First
      1. Second
      1. Third

      > Quoted heading:
      > ### Inside Quote
      > - Quoted item

      3. Third ordered
      1. Fourth ordered
      3) First paren
      1) Second paren
      """
    let blocks = MarkdownBlocks.parse(source)
    #expect(
      blocks == [
        .list(
          ordered: false,
          items: [
            .init(
              ordinal: nil,
              blocks: [
                .paragraph("First item"),
                .list(
                  ordered: false,
                  items: [
                    .init(ordinal: nil, blocks: [.paragraph("Nested bullet")]),
                    .init(ordinal: nil, blocks: [.paragraph("Second nested")]),
                  ]),
              ]),
            .init(
              ordinal: nil,
              blocks: [
                .paragraph("Second item"),
                .paragraph("Continuation paragraph"),
              ]),
          ]),
        .list(
          ordered: true,
          items: [
            .init(ordinal: 1, blocks: [.paragraph("First")]),
            .init(ordinal: 2, blocks: [.paragraph("Second")]),
            .init(ordinal: 3, blocks: [.paragraph("Third")]),
          ]),
        .blockquote([
          .paragraph("Quoted heading:"),
          .heading(level: 3, text: "Inside Quote"),
          .list(
            ordered: false,
            items: [
              .init(ordinal: nil, blocks: [.paragraph("Quoted item")])
            ]),
        ]),
        .list(
          ordered: true,
          items: [
            .init(ordinal: 3, blocks: [.paragraph("Third ordered")]),
            .init(ordinal: 4, blocks: [.paragraph("Fourth ordered")]),
          ]),
        .list(
          ordered: true,
          items: [
            .init(ordinal: 3, blocks: [.paragraph("First paren")]),
            .init(ordinal: 4, blocks: [.paragraph("Second paren")]),
          ]),
      ])

    // Ordered markers starting with a number other than 1 must not interrupt wrapped prose
    // (either standalone or inside a bullet item), while lists starting at 1 still may.
    let proseWithWrappedYears = """
      The first edition appeared in
      1984. The revised edition appeared in
      1999. Both are in print.

      - Note that the draft changed in
      1984. It was revised again in
      1999. Both versions survive.

      Intro line:
      1. First item
      2. Second item
      """
    #expect(
      MarkdownBlocks.parse(proseWithWrappedYears) == [
        .paragraph(
          "The first edition appeared in\n1984. The revised edition appeared in\n1999. Both are in print."
        ),
        .list(
          ordered: false,
          items: [
            .init(
              ordinal: nil,
              blocks: [
                .paragraph(
                  "Note that the draft changed in\n1984. It was revised again in\n1999. Both versions survive."
                )
              ])
          ]),
        .paragraph("Intro line:"),
        .list(
          ordered: true,
          items: [
            .init(ordinal: 1, blocks: [.paragraph("First item")]),
            .init(ordinal: 2, blocks: [.paragraph("Second item")]),
          ]),
      ])
  }

  @Test func testTablesAlignmentsListTerminationLimitsAndNonTables() {
    let source = """
      | Original | Revised | Notes |
      | :--- | :---: | ---: |
      | foo \\| bar | **baz** | 1 |
      | short |
      - Compare P | Q | R

      a | b
      not a delimiter
      """
    let blocks = MarkdownBlocks.parse(source)
    #expect(
      blocks == [
        .table(
          headers: ["Original", "Revised", "Notes"],
          alignments: [.leading, .center, .trailing],
          rows: [
            ["foo | bar", "**baz**", "1"],
            ["short", "", ""],
          ]),
        .list(
          ordered: false,
          items: [
            .init(ordinal: nil, blocks: [.paragraph("Compare P | Q | R")])
          ]),
        .paragraph("a | b\nnot a delimiter"),
      ])

    // Oversized column count falls back to plain paragraph.
    let wideHeaders = (1...20).map { "C\($0)" }.joined(separator: " | ")
    let wideDelims = Array(repeating: "---", count: 20).joined(separator: " | ")
    let wideTable = "\(wideHeaders)\n\(wideDelims)\n1 | 2"
    let wideBlocks = MarkdownBlocks.parse(wideTable)
    #expect(wideBlocks.count == 1)
    if case .paragraph = wideBlocks[0] {
    } else {
      Issue.record("Expected oversized-column table to fall back to paragraph, got \(wideBlocks)")
    }

    // Oversized 16-column table containing a 2-column delimiter-like row must fall back as one
    // plain paragraph without re-parsing trailing rows as a smaller table or dropping cells.
    let sixteenHeaders = (1...16).map { "H\($0)" }.joined(separator: " | ")
    let sixteenDelims = Array(repeating: "---", count: 16).joined(separator: " | ")
    let bodyRows = Array(repeating: "| a | b |", count: 25).joined(separator: "\n")
    let finalRow = (1...16).map { "V\($0)" }.joined(separator: " | ")
    let trickyOversized = "\(sixteenHeaders)\n\(sixteenDelims)\n\(bodyRows)\n| --- | --- |\n\(finalRow)"
    let trickyBlocks = MarkdownBlocks.parse(trickyOversized)
    #expect(trickyBlocks.count == 1)
    if case .paragraph(let fallbackText) = trickyBlocks[0] {
      #expect(fallbackText.contains("V16"))
    } else {
      Issue.record("Expected oversized table to stay a single paragraph, got \(trickyBlocks)")
    }
  }

  @Test func testDeepNestingBlankLinesInListAndLinkSanitization() {
    let deepQuote = String(repeating: "> ", count: 40) + "deep text"
    let blocks = MarkdownBlocks.parse(deepQuote)
    #expect(!blocks.isEmpty)

    // Many blank lines before an indented continuation must remain linear-time and preserve text.
    let blankRunList = "- First" + String(repeating: "\n", count: 4_000) + "  Continuation"
    let blankListBlocks = MarkdownBlocks.parse(blankRunList)
    #expect(
      blankListBlocks == [
        .list(
          ordered: false,
          items: [
            .init(
              ordinal: nil,
              blocks: [.paragraph("First"), .paragraph("Continuation")])
          ])
      ])

    let links = MarkdownBlocks.inlineAttributedString(
      "Visit [Docs](https://example.com), [Mail](mailto:a@b.com), [Bad](javascript:alert(1)), [Call](tel:123)."
    )
    let foundSchemes = links.runs.compactMap { $0.link?.scheme?.lowercased() }
    #expect(foundSchemes == ["https", "mailto"])

    let preview = MarkdownBlocks.plainTextPreview(
      "### **Suggested** edits\n\n- Tighten the opening `sentence`\n- Keep rhythm",
      maxCharacters: 80)
    #expect(preview == "Suggested edits Tighten the opening sentence Keep rhythm")
  }
}
