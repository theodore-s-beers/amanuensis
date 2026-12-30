import Foundation
import Testing

@testable import AmanuensisCore

struct DocumentAnalysisTests {
  private func decodeJSON(_ text: String) throws -> [String: JSONValue] {
    let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    guard case .object(let object) = decoded else {
      throw NSError(domain: "DocumentAnalysisTests", code: 1)
    }
    return object
  }

  @Test func testEmptyAndCleanDocumentReport() async throws {
    let empty = DocumentAnalysis.analyze("")
    #expect(
      empty.counts == .init(utf8Bytes: 0, characters: 0, unicodeScalars: 0, words: 0, lines: 0, paragraphs: 0)
    )
    #expect(empty.unicode.isNFC == true)
    #expect(empty.unicode.nonNFCSequences.count == 0)
    #expect(empty.unicode.combiningMarksAfterNFC.count == 0)
    #expect(empty.unicode.invisibleOrControlChars.count == 0)
    #expect(empty.whitespace.hasLeadingWhitespace == false)
    #expect(empty.whitespace.hasTrailingWhitespace == false)
    #expect(empty.whitespace.trailingNewlines == 0)
    #expect(empty.whitespace.endsWithHorizontalWhitespace == false)
    #expect(empty.whitespace.trailingWhitespaceLines.count == 0)
    #expect(empty.whitespace.interiorMultipleSpaces.count == 0)
    #expect(empty.whitespace.multipleBlankLines.count == 0)
    #expect(empty.whitespace.unusualSpaces.count == 0)
    #expect(empty.typography.unusualHyphens.count == 0)

    let cleanText =
      "First paragraph — with “curly quotes” and an apostrophe’s pause…\n\n    Indented second paragraph."
    let clean = DocumentAnalysis.analyze(cleanText)
    let stats = DocumentStats(text: cleanText)
    #expect(clean.counts.words == stats.words)
    #expect(clean.counts.characters == stats.characters)
    #expect(clean.counts.lines == 3)
    #expect(clean.counts.paragraphs == 2)
    #expect(clean.unicode.isNFC == true)
    #expect(clean.whitespace.hasLeadingWhitespace == false)
    #expect(clean.whitespace.hasTrailingWhitespace == false)
    #expect(clean.whitespace.trailingWhitespaceLines.count == 0)
    #expect(clean.whitespace.interiorMultipleSpaces.count == 0)
    #expect(clean.whitespace.multipleBlankLines.count == 0)
    #expect(clean.whitespace.unusualSpaces.count == 0)
    #expect(clean.typography.leftCurlyDoubleQuotes == 1)
    #expect(clean.typography.rightCurlyDoubleQuotes == 1)
    #expect(clean.typography.rightCurlySingleQuotes == 1)
    #expect(clean.typography.emDashes == 1)
    #expect(clean.typography.composedEllipses == 1)

    // Clean tool JSON omits samples/codepoints/truncated on zero-count findings.
    var book = Notebook()
    try book.commit([.between("", cleanText)], base: book.head, origin: .writer)
    var runner = AgentToolRunner(book: book, selection: nil)
    let raw = await runner.execute(name: "analyze_document", argumentsJSON: "{}")
    #expect(raw.utf8.count < 1_500)
    let json = try decodeJSON(raw)
    #expect(json["revision_id"] == .string(book.head.uuidString))
    if case .object(let unicode) = json["unicode"],
      case .object(let nonNFC) = unicode["non_nfc_sequences"]
    {
      #expect(nonNFC == ["count": .int(0)])
    } else {
      Issue.record("Expected compact zero-count unicode finding")
    }
  }

  @Test func testUnicodeNFCCombiningMarksEmojiAndInvisibleControls() {
    // Decomposed e + acute (non-NFC, composes away), Persian romanization s + macron-below &
    // z + diaeresis-below (NFC, combining marks remain), Angstrom singleton (non-NFC),
    // non-canonical mark order a + acute + dot-below (non-NFC + 1 combining mark after NFC).
    let text =
      "cafe\u{0301} s\u{0331} z\u{0324} \u{212B} a\u{0301}\u{0323}\n"
      + "Emoji: \u{2764}\u{FE0F} \u{1F469}\u{200D}\u{1F4BB} 1\u{FE0F}\u{20E3} \u{1F1FA}\u{1F1F8}\n"
      + "Hidden: 1\u{200D}2 \u{200B}\u{200C}\u{FEFF}\u{00AD}\u{202E}\u{0000}"

    let report = DocumentAnalysis.analyze(text, sampleLimit: 20)
    #expect(report.unicode.isNFC == false)
    // Non-NFC sequences: e+0301, U+212B, a+0301+0323 -> 3 sequences.
    #expect(report.unicode.nonNFCSequences.count == 3)
    #expect(report.unicode.nonNFCSequences.samples.count == 3)
    #expect(report.unicode.nonNFCSequences.codepoints.contains("U+0301"))
    #expect(report.unicode.nonNFCSequences.codepoints.contains("U+212B"))

    // Combining marks remaining after NFC: U+0331 (s̱), U+0324 (z̤), and U+0301 (on ạ́).
    // Emoji variation selector U+FE0F and keycap U+20E3 must NOT be flagged.
    #expect(report.unicode.combiningMarksAfterNFC.count == 3)
    #expect(report.unicode.combiningMarksAfterNFC.codepoints == ["U+0301", "U+0324", "U+0331"])
    // Verify exact UTF-8 byte range on the NFC s\u{0331} combining mark.
    if let sMarkSample = report.unicode.combiningMarksAfterNFC.samples.first(where: {
      $0.codepoints == ["U+0331"]
    }) {
      let bytes = Array(text.utf8)
      let slice = String(decoding: bytes[sMarkSample.utf8Start..<sMarkSample.utf8End], as: UTF8.self)
      #expect(slice == "\u{0331}")
    } else {
      Issue.record("Expected U+0331 combining mark sample")
    }

    // Invisible/control chars: stray ZWJ after ASCII '1', ZWSP, ZWNJ, BOM, soft hyphen, RLO, NUL.
    // ZWJ inside 👩‍💻 must NOT be flagged.
    #expect(report.unicode.invisibleOrControlChars.count == 7)
    #expect(
      report.unicode.invisibleOrControlChars.codepoints
        == ["U+0000", "U+00AD", "U+200B", "U+200C", "U+200D", "U+202E", "U+FEFF"])
    #expect(report.unicode.invisibleOrControlChars.samples.allSatisfy { $0.line == 3 })
  }

  @Test func testWhitespaceEdgesLineEndingsInteriorSpacesAndUnusualSpaces() {
    let text =
      " leading  interior   spaces  \r\n"
      + "    indented only\r\n"
      + "clean crlf\r\n"
      + "tab\there\u{00A0}nbsp\u{202F}narrow\n\n\n"
      + "cr-subline  \rnext  gap\u{2028}sep\n\n"

    let report = DocumentAnalysis.analyze(text, sampleLimit: 10)
    #expect(report.whitespace.hasLeadingWhitespace == true)
    #expect(report.whitespace.hasTrailingWhitespace == true)
    #expect(report.whitespace.trailingNewlines == 2)
    #expect(report.whitespace.endsWithHorizontalWhitespace == false)

    #expect(report.whitespace.lineEndings.crlf == 3)
    #expect(report.whitespace.lineEndings.lf == 5)
    #expect(report.whitespace.lineEndings.cr == 1)
    #expect(report.whitespace.lineEndings.unicodeSeparators == 1)

    // Trailing whitespace lines: line 1 ("...spaces  \r\n") and line 7 ("cr-subline  \r...").
    // Clean CRLF line 3 and indented line 2 must NOT be flagged.
    #expect(report.whitespace.trailingWhitespaceLines.count == 2)
    #expect(report.whitespace.trailingWhitespaceLines.sampleLines == [1, 7])

    // Interior multiple spaces: line 1 has 2 runs (leading/trailing excluded), line 7 has 1 run
    // ("next  gap"; "cr-subline  " before \r is trailing, not interior).
    #expect(report.whitespace.interiorMultipleSpaces.count == 3)
    #expect(report.whitespace.interiorMultipleSpaces.lineCount == 2)
    #expect(report.whitespace.interiorMultipleSpaces.sampleLines == [1, 7])

    // Multiple blank lines: "\n\n\n" starting after line 4 -> line 5. Trailing "\n\n" is only 2 breaks.
    #expect(report.whitespace.multipleBlankLines.count == 1)
    #expect(report.whitespace.multipleBlankLines.sampleLines == [5])

    // Unusual spaces: \t, U+00A0, U+202F.
    #expect(report.whitespace.unusualSpaces.count == 3)
    #expect(report.whitespace.unusualSpaces.codepoints == ["U+0009", "U+00A0", "U+202F"])

    // Leading blank-line run reports line 1; standalone CR run clamps to line 1.
    let leadingBlanks = DocumentAnalysis.analyze("\n\n\nhello ")
    #expect(leadingBlanks.whitespace.multipleBlankLines.count == 1)
    #expect(leadingBlanks.whitespace.multipleBlankLines.sampleLines == [1])
    #expect(leadingBlanks.whitespace.endsWithHorizontalWhitespace == true)
    #expect(leadingBlanks.whitespace.trailingNewlines == 0)

    let crOnlyBlanks = DocumentAnalysis.analyze("a\r\r\rb")
    #expect(crOnlyBlanks.counts.lines == 1)
    #expect(crOnlyBlanks.counts.paragraphs == 2)
    #expect(crOnlyBlanks.whitespace.multipleBlankLines.sampleLines == [1])
  }

  @Test func testTypographyMaximalRunsAndUnusualHyphens() {
    let text =
      "'straight' \u{2018}curly\u{2019} \"dq\" \u{201C}cdq\u{201D}\n"
      + "a-b a--b a---b a----b a\u{2013}b a\u{2014}b\n"
      + "dots... four.... ellipsis\u{2026} lookalikes: \u{2010}\u{2011}\u{2012}\u{2015}\u{2212}"

    let report = DocumentAnalysis.analyze(text, sampleLimit: 10)
    #expect(report.typography.straightSingleQuotes == 2)
    #expect(report.typography.leftCurlySingleQuotes == 1)
    #expect(report.typography.rightCurlySingleQuotes == 1)
    #expect(report.typography.straightDoubleQuotes == 2)
    #expect(report.typography.leftCurlyDoubleQuotes == 1)
    #expect(report.typography.rightCurlyDoubleQuotes == 1)
    #expect(report.typography.enDashes == 1)
    #expect(report.typography.emDashes == 1)
    #expect(report.typography.doubleHyphens == 1)
    #expect(report.typography.tripleHyphens == 1)
    #expect(report.typography.composedEllipses == 1)
    #expect(report.typography.threeDotEllipses == 1)
    #expect(report.typography.unusualHyphens.count == 5)
    #expect(
      report.typography.unusualHyphens.codepoints
        == ["U+2010", "U+2011", "U+2012", "U+2015", "U+2212"])
  }

  @Test func testSampleLimitTruncationBoundedSnippetsAndToolIntegration() async throws {
    let hugePrefix = String(repeating: "word ", count: 1_000)
    let line = hugePrefix + "a\u{00A0}b " + hugePrefix
    let text = (0..<12).map { _ in line }.joined(separator: "\n")

    var book = Notebook()
    try book.commit([.between("", text)], base: book.head, origin: .writer)
    book.messages.append(Message(fromWriter: true, text: "Check formatting."))

    var runner = AgentToolRunner(book: book, selection: nil)
    let raw = await runner.execute(
      name: "analyze_document", argumentsJSON: #"{"sample_limit":3}"#)
    let json = try decodeJSON(raw)
    #expect(json["sample_limit"] == .int(3))

    if case .object(let ws) = json["whitespace"],
      case .object(let unusual) = ws["unusual_spaces"],
      case .array(let samples) = unusual["samples"]
    {
      #expect(unusual["count"] == .int(12))
      #expect(unusual["truncated"] == .bool(true))
      #expect(samples.count == 3)
      if case .object(let first) = samples.first,
        case .string(let snippet) = first["text"]
      {
        #expect(snippet.utf8.count <= 180)
        #expect(snippet.contains("a\u{00A0}b"))
      } else {
        Issue.record("Expected bounded snippet in unusual_spaces sample")
      }
    } else {
      Issue.record("Expected unusual_spaces finding")
    }

    // Rejects unexpected document_id just like other current-document-only tools.
    let rejected = try decodeJSON(
      await runner.execute(
        name: "analyze_document", argumentsJSON: #"{"document_id":"\#(UUID().uuidString)"}"#))
    #expect(rejected["error"] != nil)

    // Progress text and end-to-end AssistantClient invocation.
    #expect(
      AssistantClient.Progress.runningTool(name: "analyze_document", detail: nil).displayText
        == "Analyzing document…")

    final class State: @unchecked Sendable {
      private let lock = NSLock()
      private var _round = 0
      private var _secondRequest = ""
      private var _progress: [AssistantClient.Progress] = []
      var secondRequest: String {
        lock.lock()
        defer { lock.unlock() }
        return _secondRequest
      }
      var progress: [AssistantClient.Progress] {
        lock.lock()
        defer { lock.unlock() }
        return _progress
      }
      func recordProgress(_ p: AssistantClient.Progress) {
        lock.lock()
        defer { lock.unlock() }
        _progress.append(p)
      }
      func nextRound(_ body: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        _round += 1
        if _round == 2 { _secondRequest = body }
        return _round
      }
    }
    let state = State()

    let client = AssistantClient(
      provider: .openAI,
      model: "gpt-4o",
      key: "sk-test",
      hasConsent: { $0 == .openAI },
      transport: { request in
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        let round = state.nextRound(body)
        let http = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        if round == 1 {
          let payload = """
            {"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[
              {"id":"call_analyze","type":"function","function":{"name":"analyze_document","arguments":"{\\"sample_limit\\":2}"}}
            ]}}]}
            """
          return (Data(payload.utf8), http)
        }
        let payload =
          #"{"choices":[{"message":{"role":"assistant","content":"Found 12 non-breaking spaces."}}]}"#
        return (Data(payload.utf8), http)
      })

    let reply = try await client.reply(
      in: book,
      selection: nil,
      onProgress: { state.recordProgress($0) })
    #expect(reply.text == "Found 12 non-breaking spaces.")
    #expect(state.secondRequest.contains("U+00A0"))
    #expect(state.progress.contains(.runningTool(name: "analyze_document", detail: nil)))
  }

  @Test func testBoundedCodepointsBlankLineLocationsStrayEmojiCharsAndSpanClarity() async throws {
    // 1) Bounded per-sample and aggregate codepoints even on pathological input.
    let zalgo = "e" + String(repeating: "\u{0301}", count: 10_000)
    var zalgoBook = Notebook()
    try zalgoBook.commit([.between("", zalgo)], base: zalgoBook.head, origin: .writer)
    var zalgoRunner = AgentToolRunner(book: zalgoBook, selection: nil)
    let zalgoRaw = await zalgoRunner.execute(
      name: "analyze_document", argumentsJSON: #"{"sample_limit":1}"#)
    #expect(zalgoRaw.utf8.count < 4_000)
    let zalgoJSON = try decodeJSON(zalgoRaw)
    if case .object(let unicode) = zalgoJSON["unicode"],
      case .object(let nonNFC) = unicode["non_nfc_sequences"],
      case .array(let samples) = nonNFC["samples"],
      case .object(let firstSample) = samples.first,
      case .array(let cps) = firstSample["codepoints"],
      case .object(let combining) = unicode["combining_marks_after_nfc"]
    {
      #expect(nonNFC["count"] == .int(1))
      #expect(cps.count == 16)
      #expect(firstSample["codepoints_truncated"] == .bool(true))
      #expect(combining["count"] == .int(9_999))
      #expect(combining["truncated"] == .bool(true))
      if case .array(let combSamples) = combining["samples"],
        case .object(let combFirst) = combSamples.first
      {
        #expect(combFirst["span"] == .string("cluster"))
      } else {
        Issue.record("Expected combining mark sample with cluster span")
      }
    } else {
      Issue.record("Expected bounded non-NFC and combining findings on zalgo input")
    }

    // Aggregate distinct codepoint array is capped at 32 with codepoints_truncated: true.
    let distinctMarks = (0x0300..<0x0328).compactMap { Unicode.Scalar($0) }
      .map { "q" + String($0) }
      .joined(separator: " ")
    let distinctReport = DocumentAnalysis.analyze(distinctMarks, sampleLimit: 5)
    #expect(distinctReport.unicode.combiningMarksAfterNFC.count == 40)
    #expect(distinctReport.unicode.combiningMarksAfterNFC.codepoints.count == 32)
    #expect(distinctReport.unicode.combiningMarksAfterNFC.codepointsTruncated == true)

    // 2) Multiple blank lines across mixed line breaks, leading blanks, and whitespace-only lines.
    let crBeforeLF = DocumentAnalysis.analyze("A\r\r\rB\nC")
    #expect(crBeforeLF.whitespace.multipleBlankLines.count == 1)
    #expect(crBeforeLF.whitespace.multipleBlankLines.sampleLines == [1])

    let leadingTwo = DocumentAnalysis.analyze("\n\nB")
    #expect(leadingTwo.whitespace.multipleBlankLines.count == 1)
    #expect(leadingTwo.whitespace.multipleBlankLines.sampleLines == [1])

    let whitespaceOnlyBlanks = DocumentAnalysis.analyze("A\n \n\t\nB")
    #expect(whitespaceOnlyBlanks.whitespace.multipleBlankLines.count == 1)
    #expect(whitespaceOnlyBlanks.whitespace.multipleBlankLines.sampleLines == [2])

    let normalPara = DocumentAnalysis.analyze("A\n\nB")
    #expect(normalPara.whitespace.multipleBlankLines.count == 0)

    let singleTrailingBlank = DocumentAnalysis.analyze("A\n\n")
    #expect(singleTrailingBlank.whitespace.multipleBlankLines.count == 0)

    let twoTrailingBlanks = DocumentAnalysis.analyze("A\n\n\n")
    #expect(twoTrailingBlanks.whitespace.multipleBlankLines.count == 1)
    #expect(twoTrailingBlanks.whitespace.multipleBlankLines.sampleLines == [2])

    // 3) Stray variation selector, dangling ZWJ after emoji, and standalone keycap mark are caught,
    // while legitimate emoji sequences remain clean.
    let legitEmoji =
      "\u{2764}\u{FE0F} 1\u{FE0F} #\u{FE0E} \u{1F469}\u{200D}\u{1F4BB} "
      + "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} "
      + "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308} 1\u{FE0F}\u{20E3} #\u{20E3} "
      + "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F} \u{1F1FA}\u{1F1F8}"
    let legitReport = DocumentAnalysis.analyze(legitEmoji)
    #expect(legitReport.unicode.combiningMarksAfterNFC.count == 0)
    #expect(legitReport.unicode.invisibleOrControlChars.count == 0)

    let strayVS = DocumentAnalysis.analyze("\u{FE0F}")
    #expect(strayVS.unicode.invisibleOrControlChars.count == 1)
    #expect(strayVS.unicode.invisibleOrControlChars.codepoints == ["U+FE0F"])

    let letterVS = DocumentAnalysis.analyze("a\u{FE0F} \u{00E9}\u{FE0F} \u{03B1}\u{FE0F}")
    #expect(letterVS.unicode.invisibleOrControlChars.count == 3)

    // Oversized or non-alphanumeric flag tag sequences must be caught.
    let bloatedFlag = "\u{1F3F4}" + String(repeating: "\u{E0061}", count: 40) + "\u{E007F}"
    let bloatedReport = DocumentAnalysis.analyze(bloatedFlag)
    #expect(bloatedReport.unicode.invisibleOrControlChars.count == 41)
    let invalidCharFlag = "\u{1F3F4}\u{E0020}\u{E007F}"
    let invalidCharFlagReport = DocumentAnalysis.analyze(invalidCharFlag)
    #expect(invalidCharFlagReport.unicode.invisibleOrControlChars.count == 2)

    let danglingZWJ = DocumentAnalysis.analyze("\u{1F600}\u{200D}")
    #expect(danglingZWJ.unicode.invisibleOrControlChars.count == 1)
    #expect(danglingZWJ.unicode.invisibleOrControlChars.codepoints == ["U+200D"])

    let doubleZWJ = DocumentAnalysis.analyze("\u{1F469}\u{200D}\u{200D}\u{1F4BB}")
    #expect(doubleZWJ.unicode.invisibleOrControlChars.count == 2)

    let standaloneKeycap = DocumentAnalysis.analyze("\u{20E3} a\u{20E3}")
    #expect(standaloneKeycap.unicode.combiningMarksAfterNFC.count == 2)
    #expect(standaloneKeycap.unicode.combiningMarksAfterNFC.codepoints == ["U+20E3"])

    // 4) Combining-mark sample span distinguishes NFC scalar span vs non-NFC cluster span.
    let mixedCombining = "s\u{0331} a\u{0301}\u{0323}"
    var mixedBook = Notebook()
    try mixedBook.commit([.between("", mixedCombining)], base: mixedBook.head, origin: .writer)
    var mixedRunner = AgentToolRunner(book: mixedBook, selection: nil)
    let mixedJSON = try decodeJSON(
      await mixedRunner.execute(name: "analyze_document", argumentsJSON: "{}"))
    if case .object(let unicode) = mixedJSON["unicode"],
      case .object(let comb) = unicode["combining_marks_after_nfc"],
      case .array(let samples) = comb["samples"], samples.count == 2,
      case .object(let nfcSample) = samples[0],
      case .object(let nonNFCSample) = samples[1]
    {
      #expect(nfcSample["span"] == nil)
      #expect(nfcSample["utf8_start"] == .int(1))
      #expect(nfcSample["utf8_end"] == .int(3))
      #expect(nonNFCSample["span"] == .string("cluster"))
      #expect(nonNFCSample["utf8_start"] == .int(4))
      #expect(nonNFCSample["utf8_end"] == .int(9))
    } else {
      Issue.record("Expected two combining-mark samples distinguishing NFC vs non-NFC span")
    }
  }
}
