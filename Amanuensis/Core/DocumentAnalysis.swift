import Foundation

struct DocumentAnalysis: Sendable, Equatable {
  struct Counts: Sendable, Equatable {
    let utf8Bytes: Int
    let characters: Int
    let unicodeScalars: Int
    let words: Int
    let lines: Int
    let paragraphs: Int
  }

  struct FindingSample: Sendable, Equatable {
    let line: Int
    let utf8Start: Int
    let utf8End: Int
    let codepoints: [String]
    let codepointsTruncated: Bool
    let spansWholeCluster: Bool
    let text: String

    init(
      line: Int,
      utf8Start: Int,
      utf8End: Int,
      codepoints: [String],
      codepointsTruncated: Bool = false,
      spansWholeCluster: Bool = false,
      text: String
    ) {
      self.line = line
      self.utf8Start = utf8Start
      self.utf8End = utf8End
      self.codepoints = codepoints
      self.codepointsTruncated = codepointsTruncated
      self.spansWholeCluster = spansWholeCluster
      self.text = text
    }
  }

  struct DetailedFinding: Sendable, Equatable {
    let count: Int
    let codepoints: [String]
    let distinctCodepointCount: Int
    let samples: [FindingSample]

    var truncated: Bool { count > samples.count }
    var codepointsTruncated: Bool { distinctCodepointCount > codepoints.count }
  }

  struct LineFinding: Sendable, Equatable {
    let count: Int
    let sampleLines: [Int]

    var truncated: Bool { count > sampleLines.count }
  }

  struct InteriorSpacesFinding: Sendable, Equatable {
    let count: Int
    let lineCount: Int
    let sampleLines: [Int]

    var truncated: Bool { lineCount > sampleLines.count }
  }

  struct LineEndings: Sendable, Equatable {
    let lf: Int
    let crlf: Int
    let cr: Int
    let unicodeSeparators: Int
  }

  struct UnicodeReport: Sendable, Equatable {
    let isNFC: Bool
    let nonNFCSequences: DetailedFinding
    let combiningMarksAfterNFC: DetailedFinding
    let invisibleOrControlChars: DetailedFinding
  }

  struct WhitespaceReport: Sendable, Equatable {
    let hasLeadingWhitespace: Bool
    let hasTrailingWhitespace: Bool
    let trailingNewlines: Int
    let endsWithHorizontalWhitespace: Bool
    let lineEndings: LineEndings
    let trailingWhitespaceLines: LineFinding
    let interiorMultipleSpaces: InteriorSpacesFinding
    let multipleBlankLines: LineFinding
    let unusualSpaces: DetailedFinding
  }

  struct TypographyReport: Sendable, Equatable {
    let straightSingleQuotes: Int
    let leftCurlySingleQuotes: Int
    let rightCurlySingleQuotes: Int
    let straightDoubleQuotes: Int
    let leftCurlyDoubleQuotes: Int
    let rightCurlyDoubleQuotes: Int
    let enDashes: Int
    let emDashes: Int
    let doubleHyphens: Int
    let tripleHyphens: Int
    let composedEllipses: Int
    let threeDotEllipses: Int
    let unusualHyphens: DetailedFinding
  }

  let counts: Counts
  let unicode: UnicodeReport
  let whitespace: WhitespaceReport
  let typography: TypographyReport

  private static let snippetMarginBytes = 40
  private static let maxSnippetBytes = 160
  private static let maxSampleCodepoints = 16
  private static let maxAggregateCodepoints = 32

  static func analyze(_ text: String, sampleLimit: Int = 5) -> DocumentAnalysis {
    let clampedLimit = max(0, sampleLimit)
    let stats = DocumentStats(text: text)
    let bytes = Array(text.utf8)

    // Precompute 1-based LF line starts for fast line lookups and same-line snippets.
    var lineStarts: [Int] = [0]
    for (idx, byte) in bytes.enumerated() where byte == 0x0A {
      lineStarts.append(idx + 1)
    }
    let lineCount = bytes.isEmpty ? 0 : lineStarts.count

    func lineNumber(forUTF8Offset offset: Int) -> Int {
      guard !lineStarts.isEmpty else { return 1 }
      var lo = 0
      var hi = lineStarts.count - 1
      while lo < hi {
        let mid = (lo + hi + 1) / 2
        if lineStarts[mid] <= offset {
          lo = mid
        } else {
          hi = mid - 1
        }
      }
      return lo + 1
    }

    func isScalarBoundary(_ i: Int) -> Bool {
      i == bytes.count || (bytes[i] & 0xC0) != 0x80
    }

    func snippet(around range: Range<Int>, line: Int) -> String {
      let lineStart = lineStarts[line - 1]
      var lineEnd = line < lineStarts.count ? lineStarts[line] - 1 : bytes.count
      if lineEnd > lineStart && bytes[lineEnd - 1] == 0x0D {
        lineEnd -= 1
      }
      let clampedStart = max(lineStart, min(range.lowerBound, lineEnd))
      let clampedEnd = max(clampedStart, min(range.upperBound, lineEnd))

      var windowStart = max(lineStart, clampedStart - snippetMarginBytes)
      while windowStart < clampedStart && !isScalarBoundary(windowStart) {
        windowStart += 1
      }
      var windowEnd = min(lineEnd, clampedEnd + snippetMarginBytes)
      if windowEnd - windowStart > maxSnippetBytes {
        windowEnd = min(lineEnd, windowStart + maxSnippetBytes)
      }
      while windowEnd > windowStart && !isScalarBoundary(windowEnd) {
        windowEnd -= 1
      }
      var result = String(decoding: bytes[windowStart..<windowEnd], as: UTF8.self)
      if windowStart > lineStart { result = "…" + result }
      if windowEnd < lineEnd { result += "…" }
      return result
    }

    let nfcText = text.precomposedStringWithCanonicalMapping
    let isNFC = text.utf8.elementsEqual(nfcText.utf8)

    var nonNFCCount = 0
    var nonNFCCodepoints: Set<String> = []
    var nonNFCSamples: [FindingSample] = []

    var combiningCount = 0
    var combiningCodepoints: Set<String> = []
    var combiningSamples: [FindingSample] = []

    var invisibleCount = 0
    var invisibleCodepoints: Set<String> = []
    var invisibleSamples: [FindingSample] = []

    var unusualSpaceCount = 0
    var unusualSpaceCodepoints: Set<String> = []
    var unusualSpaceSamples: [FindingSample] = []

    var unusualHyphenCount = 0
    var unusualHyphenCodepoints: Set<String> = []
    var unusualHyphenSamples: [FindingSample] = []

    var straightSingleQuotes = 0
    var leftCurlySingleQuotes = 0
    var rightCurlySingleQuotes = 0
    var straightDoubleQuotes = 0
    var leftCurlyDoubleQuotes = 0
    var rightCurlyDoubleQuotes = 0
    var enDashes = 0
    var emDashes = 0
    var composedEllipses = 0

    func makeDetailedFinding(
      count: Int,
      codepoints: Set<String>,
      samples: [FindingSample]
    ) -> DetailedFinding {
      let sorted = codepoints.sorted()
      let capped =
        sorted.count > maxAggregateCodepoints
        ? Array(sorted.prefix(maxAggregateCodepoints))
        : sorted
      return DetailedFinding(
        count: count,
        codepoints: capped,
        distinctCodepointCount: sorted.count,
        samples: samples)
    }

    // Pass 1: Grapheme-cluster pass for NFC, combining marks after NFC, invisible/control chars,
    // unusual spaces, unusual hyphens, and single-scalar typography counts.
    var clusterIndex = text.startIndex
    var clusterUTF8Offset = 0
    while clusterIndex < text.endIndex {
      let nextClusterIndex = text.index(after: clusterIndex)
      let cluster = text[clusterIndex..<nextClusterIndex]
      let clusterBytes = cluster.utf8.count
      let clusterRange = clusterUTF8Offset..<(clusterUTF8Offset + clusterBytes)
      let clusterLine = lineNumber(forUTF8Offset: clusterUTF8Offset)
      let clusterScalars = Array(cluster.unicodeScalars)
      let keycapCluster = isValidKeycapCluster(clusterScalars)
      let flagTagCluster = isValidFlagTagCluster(clusterScalars)

      // 1a) Non-NFC sequences & combining marks remaining after NFC.
      let clusterStr = String(cluster)
      let clusterNFC = isNFC ? clusterStr : clusterStr.precomposedStringWithCanonicalMapping
      let clusterIsNFC = isNFC || clusterStr.utf8.elementsEqual(clusterNFC.utf8)
      if !clusterIsNFC {
        nonNFCCount += 1
        var sampleCodepoints: [String] = []
        sampleCodepoints.reserveCapacity(min(clusterScalars.count, maxSampleCodepoints))
        for s in clusterScalars {
          let cp = formatCodepoint(s)
          nonNFCCodepoints.insert(cp)
          if sampleCodepoints.count < maxSampleCodepoints {
            sampleCodepoints.append(cp)
          }
        }
        if nonNFCSamples.count < clampedLimit {
          nonNFCSamples.append(
            FindingSample(
              line: clusterLine,
              utf8Start: clusterRange.lowerBound,
              utf8End: clusterRange.upperBound,
              codepoints: sampleCodepoints,
              codepointsTruncated: clusterScalars.count > maxSampleCodepoints,
              text: snippet(around: clusterRange, line: clusterLine)))
        }
      }

      var nfcScalarOffset = clusterUTF8Offset
      for scalar in clusterNFC.unicodeScalars {
        let scalarLen = scalar.utf8.count
        if isCombiningMark(scalar, inValidKeycapCluster: keycapCluster) {
          combiningCount += 1
          let cp = formatCodepoint(scalar)
          combiningCodepoints.insert(cp)
          if combiningSamples.count < clampedLimit {
            let sampleRange =
              clusterIsNFC
              ? nfcScalarOffset..<(nfcScalarOffset + scalarLen)
              : clusterRange
            combiningSamples.append(
              FindingSample(
                line: clusterLine,
                utf8Start: sampleRange.lowerBound,
                utf8End: sampleRange.upperBound,
                codepoints: [cp],
                spansWholeCluster: !clusterIsNFC,
                text: snippet(around: sampleRange, line: clusterLine)))
          }
        }
        nfcScalarOffset += scalarLen
      }

      // 1b) Per-scalar checks within the original cluster.
      var scalarOffset = clusterUTF8Offset
      for (scalarIdx, scalar) in clusterScalars.enumerated() {
        let scalarLen = scalar.utf8.count
        let scalarRange = scalarOffset..<(scalarOffset + scalarLen)
        let scalarLine = lineNumber(forUTF8Offset: scalarOffset)

        if isUnusualSpace(scalar) {
          unusualSpaceCount += 1
          let cp = formatCodepoint(scalar)
          unusualSpaceCodepoints.insert(cp)
          if unusualSpaceSamples.count < clampedLimit {
            unusualSpaceSamples.append(
              FindingSample(
                line: scalarLine,
                utf8Start: scalarRange.lowerBound,
                utf8End: scalarRange.upperBound,
                codepoints: [cp],
                text: snippet(around: scalarRange, line: scalarLine)))
          }
        } else if isInvisibleOrControl(
          scalar,
          at: scalarIdx,
          in: clusterScalars,
          isValidFlagTagCluster: flagTagCluster)
        {
          invisibleCount += 1
          let cp = formatCodepoint(scalar)
          invisibleCodepoints.insert(cp)
          if invisibleSamples.count < clampedLimit {
            invisibleSamples.append(
              FindingSample(
                line: scalarLine,
                utf8Start: scalarRange.lowerBound,
                utf8End: scalarRange.upperBound,
                codepoints: [cp],
                text: snippet(around: scalarRange, line: scalarLine)))
          }
        } else if isUnusualHyphen(scalar) {
          unusualHyphenCount += 1
          let cp = formatCodepoint(scalar)
          unusualHyphenCodepoints.insert(cp)
          if unusualHyphenSamples.count < clampedLimit {
            unusualHyphenSamples.append(
              FindingSample(
                line: scalarLine,
                utf8Start: scalarRange.lowerBound,
                utf8End: scalarRange.upperBound,
                codepoints: [cp],
                text: snippet(around: scalarRange, line: scalarLine)))
          }
        } else {
          switch scalar.value {
          case 0x0027: straightSingleQuotes += 1
          case 0x2018: leftCurlySingleQuotes += 1
          case 0x2019: rightCurlySingleQuotes += 1
          case 0x0022: straightDoubleQuotes += 1
          case 0x201C: leftCurlyDoubleQuotes += 1
          case 0x201D: rightCurlyDoubleQuotes += 1
          case 0x2013: enDashes += 1
          case 0x2014: emDashes += 1
          case 0x2026: composedEllipses += 1
          default: break
          }
        }

        scalarOffset += scalarLen
      }

      clusterIndex = nextClusterIndex
      clusterUTF8Offset += clusterBytes
    }

    // Defensive fallback: if whole-string NFC differs from raw bytes across a rare cross-cluster
    // boundary, ensure nonNFCSequences still reflects !isNFC accurately.
    if !isNFC && nonNFCCount == 0 {
      let nfcBytes = Array(nfcText.utf8)
      var diffStart = 0
      let minCount = min(bytes.count, nfcBytes.count)
      while diffStart < minCount && bytes[diffStart] == nfcBytes[diffStart] {
        diffStart += 1
      }
      while diffStart > 0 && !isScalarBoundary(diffStart) {
        diffStart -= 1
      }
      var diffEnd = min(bytes.count, diffStart + 1)
      while diffEnd < bytes.count && !isScalarBoundary(diffEnd) {
        diffEnd += 1
      }
      let line = lineNumber(forUTF8Offset: diffStart)
      let sliceText = String(decoding: bytes[diffStart..<diffEnd], as: UTF8.self)
      let cps = sliceText.unicodeScalars.map(formatCodepoint)
      nonNFCCount = 1
      nonNFCCodepoints.formUnion(cps)
      if clampedLimit > 0 {
        nonNFCSamples.append(
          FindingSample(
            line: line,
            utf8Start: diffStart,
            utf8End: diffEnd,
            codepoints: cps,
            text: snippet(around: diffStart..<diffEnd, line: line)))
      }
    }

    // Pass 2: Maximal runs of '-' (for -- / ---), '.' (for ...), line endings, multiple blank
    // lines, document edge whitespace, and paragraph counts.
    var doubleHyphens = 0
    var tripleHyphens = 0
    var threeDotEllipses = 0
    var hyphenRun = 0
    var dotRun = 0

    func flushPunctuationRuns() {
      if hyphenRun == 2 {
        doubleHyphens += 1
      } else if hyphenRun == 3 {
        tripleHyphens += 1
      }
      hyphenRun = 0
      if dotRun == 3 {
        threeDotEllipses += 1
      }
      dotRun = 0
    }

    var lfCount = 0
    var crlfCount = 0
    var crCount = 0
    var unicodeSepCount = 0

    var multipleBlankLineCount = 0
    var multipleBlankSampleLines: [Int] = []
    var consecutiveBlankLines = 0
    var firstBlankLineLFLine = 1

    func flushBlankRun() {
      if consecutiveBlankLines >= 2 {
        multipleBlankLineCount += 1
        if multipleBlankSampleLines.count < clampedLimit {
          multipleBlankSampleLines.append(firstBlankLineLFLine)
        }
      }
      consecutiveBlankLines = 0
    }

    var paragraphs = 0
    var inParagraph = false
    var currentLogicalLineHasContent = false
    var currentLogicalLineLFLine = 1

    let scalars = Array(text.unicodeScalars)
    var sIdx = 0
    while sIdx < scalars.count {
      let s = scalars[sIdx]

      if s.value == 0x002D {
        if dotRun == 3 { threeDotEllipses += 1 }
        dotRun = 0
        hyphenRun += 1
      } else if s.value == 0x002E {
        if hyphenRun == 2 {
          doubleHyphens += 1
        } else if hyphenRun == 3 {
          tripleHyphens += 1
        }
        hyphenRun = 0
        dotRun += 1
      } else {
        flushPunctuationRuns()
      }

      if isLineBreakScalar(s) {
        if s.value == 0x000D && sIdx + 1 < scalars.count && scalars[sIdx + 1].value == 0x000A {
          crlfCount += 1
          sIdx += 1
        } else if s.value == 0x000A {
          lfCount += 1
        } else if s.value == 0x000D {
          crCount += 1
        } else {
          unicodeSepCount += 1
        }

        if currentLogicalLineHasContent {
          flushBlankRun()
          if !inParagraph {
            paragraphs += 1
            inParagraph = true
          }
        } else {
          if consecutiveBlankLines == 0 {
            firstBlankLineLFLine = currentLogicalLineLFLine
          }
          consecutiveBlankLines += 1
          inParagraph = false
        }
        currentLogicalLineHasContent = false
        currentLogicalLineLFLine = 1 + lfCount + crlfCount
      } else {
        if !isHorizontalWhitespace(s) {
          flushBlankRun()
          currentLogicalLineHasContent = true
        }
      }

      sIdx += 1
    }
    flushPunctuationRuns()
    flushBlankRun()
    if currentLogicalLineHasContent && !inParagraph {
      paragraphs += 1
    }

    // Document edge whitespace.
    let hasLeadingWhitespace = scalars.first.map { $0.properties.isWhitespace } ?? false
    let hasTrailingWhitespace = scalars.last.map { $0.properties.isWhitespace } ?? false
    let endsWithHorizontalWhitespace = scalars.last.map(isHorizontalWhitespace) ?? false
    var trailingNewlines = 0
    var tailIdx = scalars.count - 1
    while tailIdx >= 0 && isLineBreakScalar(scalars[tailIdx]) {
      if scalars[tailIdx].value == 0x000A && tailIdx > 0 && scalars[tailIdx - 1].value == 0x000D {
        tailIdx -= 2
      } else {
        tailIdx -= 1
      }
      trailingNewlines += 1
    }

    // Pass 3: Per-LF-line checks for trailing horizontal whitespace and interior multiple spaces.
    var trailingWhitespaceLineCount = 0
    var trailingWhitespaceSampleLines: [Int] = []

    var interiorSpaceRunCount = 0
    var interiorSpaceLineCount = 0
    var interiorSpaceSampleLines: [Int] = []

    if !bytes.isEmpty {
      for lineIdx in 0..<lineStarts.count {
        let start = lineStarts[lineIdx]
        var end = lineIdx + 1 < lineStarts.count ? lineStarts[lineIdx + 1] - 1 : bytes.count
        if end > start && bytes[end - 1] == 0x0D {
          end -= 1
        }
        guard end > start else { continue }
        let lineText = String(decoding: bytes[start..<end], as: UTF8.self)
        let lineNum = lineIdx + 1
        let sublines = lineText.unicodeScalars.split(
          omittingEmptySubsequences: false, whereSeparator: isLineBreakScalar)

        var lineHasTrailingWhitespace = false
        var runsOnLine = 0
        for subline in sublines {
          let subScalars = Array(subline)
          guard !subScalars.isEmpty else { continue }
          if let last = subScalars.last, isHorizontalWhitespace(last) {
            lineHasTrailingWhitespace = true
          }

          // Find first and last non-horizontal-whitespace scalars so neither leading indentation
          // nor trailing whitespace is counted as interior multiple spaces.
          if let firstContent = subScalars.firstIndex(where: { !isHorizontalWhitespace($0) }),
            let lastContent = subScalars.lastIndex(where: { !isHorizontalWhitespace($0) }),
            firstContent < lastContent
          {
            var spaceRun = 0
            for i in firstContent...lastContent {
              if subScalars[i].value == 0x0020 {
                spaceRun += 1
              } else {
                if spaceRun >= 2 { runsOnLine += 1 }
                spaceRun = 0
              }
            }
          }
        }

        if lineHasTrailingWhitespace {
          trailingWhitespaceLineCount += 1
          if trailingWhitespaceSampleLines.count < clampedLimit {
            trailingWhitespaceSampleLines.append(lineNum)
          }
        }
        if runsOnLine > 0 {
          interiorSpaceRunCount += runsOnLine
          interiorSpaceLineCount += 1
          if interiorSpaceSampleLines.count < clampedLimit {
            interiorSpaceSampleLines.append(lineNum)
          }
        }
      }
    }

    return DocumentAnalysis(
      counts: Counts(
        utf8Bytes: bytes.count,
        characters: stats.characters,
        unicodeScalars: scalars.count,
        words: stats.words,
        lines: lineCount,
        paragraphs: paragraphs),
      unicode: UnicodeReport(
        isNFC: isNFC,
        nonNFCSequences: makeDetailedFinding(
          count: nonNFCCount,
          codepoints: nonNFCCodepoints,
          samples: nonNFCSamples),
        combiningMarksAfterNFC: makeDetailedFinding(
          count: combiningCount,
          codepoints: combiningCodepoints,
          samples: combiningSamples),
        invisibleOrControlChars: makeDetailedFinding(
          count: invisibleCount,
          codepoints: invisibleCodepoints,
          samples: invisibleSamples)),
      whitespace: WhitespaceReport(
        hasLeadingWhitespace: hasLeadingWhitespace,
        hasTrailingWhitespace: hasTrailingWhitespace,
        trailingNewlines: trailingNewlines,
        endsWithHorizontalWhitespace: endsWithHorizontalWhitespace,
        lineEndings: LineEndings(
          lf: lfCount,
          crlf: crlfCount,
          cr: crCount,
          unicodeSeparators: unicodeSepCount),
        trailingWhitespaceLines: LineFinding(
          count: trailingWhitespaceLineCount,
          sampleLines: trailingWhitespaceSampleLines),
        interiorMultipleSpaces: InteriorSpacesFinding(
          count: interiorSpaceRunCount,
          lineCount: interiorSpaceLineCount,
          sampleLines: interiorSpaceSampleLines),
        multipleBlankLines: LineFinding(
          count: multipleBlankLineCount,
          sampleLines: multipleBlankSampleLines),
        unusualSpaces: makeDetailedFinding(
          count: unusualSpaceCount,
          codepoints: unusualSpaceCodepoints,
          samples: unusualSpaceSamples)),
      typography: TypographyReport(
        straightSingleQuotes: straightSingleQuotes,
        leftCurlySingleQuotes: leftCurlySingleQuotes,
        rightCurlySingleQuotes: rightCurlySingleQuotes,
        straightDoubleQuotes: straightDoubleQuotes,
        leftCurlyDoubleQuotes: leftCurlyDoubleQuotes,
        rightCurlyDoubleQuotes: rightCurlyDoubleQuotes,
        enDashes: enDashes,
        emDashes: emDashes,
        doubleHyphens: doubleHyphens,
        tripleHyphens: tripleHyphens,
        composedEllipses: composedEllipses,
        threeDotEllipses: threeDotEllipses,
        unusualHyphens: makeDetailedFinding(
          count: unusualHyphenCount,
          codepoints: unusualHyphenCodepoints,
          samples: unusualHyphenSamples)))
  }

  // MARK: - Scalar Classification Helpers

  private static func formatCodepoint(_ scalar: Unicode.Scalar) -> String {
    let hex = String(scalar.value, radix: 16, uppercase: true)
    if hex.count < 4 {
      return "U+" + String(repeating: "0", count: 4 - hex.count) + hex
    }
    return "U+" + hex
  }

  private static func isHorizontalWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value == 0x0020
      || scalar.value == 0x0009
      || scalar.properties.generalCategory == .spaceSeparator
  }

  private static func isUnusualSpace(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value == 0x0009
      || (scalar.properties.generalCategory == .spaceSeparator && scalar.value != 0x0020)
  }

  private static func isLineBreakScalar(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x000A, 0x000D, 0x0085, 0x2028, 0x2029:
      return true
    default:
      return false
    }
  }

  private static func isUnusualHyphen(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x2010, 0x2011, 0x2012, 0x2015, 0x2212:
      return true
    default:
      return false
    }
  }

  private static func isKeycapBase(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value == 0x0023 || scalar.value == 0x002A || (0x0030...0x0039).contains(scalar.value)
  }

  private static func isValidKeycapCluster(_ scalars: [Unicode.Scalar]) -> Bool {
    switch scalars.count {
    case 2:
      return isKeycapBase(scalars[0]) && scalars[1].value == 0x20E3
    case 3:
      return isKeycapBase(scalars[0]) && scalars[1].value == 0xFE0F
        && scalars[2].value == 0x20E3
    default:
      return false
    }
  }

  private static func isValidFlagTagCluster(_ scalars: [Unicode.Scalar]) -> Bool {
    guard (3...32).contains(scalars.count),
      scalars.first?.value == 0x1F3F4,
      scalars.last?.value == 0xE007F
    else {
      return false
    }
    return scalars[1..<(scalars.count - 1)].allSatisfy { s in
      (0xE0030...0xE0039).contains(s.value) || (0xE0061...0xE007A).contains(s.value)
    }
  }

  private static func isEmojiComponent(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.isEmojiPresentation || (!scalar.isASCII && scalar.properties.isEmoji)
  }

  private static func isCombiningMark(
    _ scalar: Unicode.Scalar,
    inValidKeycapCluster: Bool
  ) -> Bool {
    if scalar.properties.isVariationSelector { return false }
    if inValidKeycapCluster && scalar.value == 0x20E3 { return false }
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark:
      return true
    default:
      return false
    }
  }

  private static func isInvisibleOrControl(
    _ scalar: Unicode.Scalar,
    at index: Int,
    in clusterScalars: [Unicode.Scalar],
    isValidFlagTagCluster: Bool
  ) -> Bool {
    if scalar.properties.isVariationSelector {
      guard index > 0 else { return true }
      let prev = clusterScalars[index - 1]
      if scalar.value == 0xFE0E || scalar.value == 0xFE0F {
        return !prev.properties.isEmoji
      }
      if prev.isASCII || prev.properties.isVariationSelector
        || prev.properties.generalCategory == .control
        || prev.properties.generalCategory == .format
        || prev.properties.generalCategory == .spaceSeparator
      {
        return true
      }
      return false
    }

    switch scalar.properties.generalCategory {
    case .control:
      // Exclude standard line breaks (\n, \r, NEL) and tab (\t, reported in unusual_spaces).
      switch scalar.value {
      case 0x0009, 0x000A, 0x000D, 0x0085:
        return false
      default:
        return true
      }
    case .format:
      if scalar.value == 0x200D {
        // ZWJ is only a valid emoji joiner when strictly between two emoji components
        // (neither leading, nor dangling at the end, nor consecutive ZWJ).
        let validJoin =
          index > 0
          && index + 1 < clusterScalars.count
          && clusterScalars[index - 1].value != 0x200D
          && clusterScalars[index + 1].value != 0x200D
          && isEmojiComponent(clusterScalars[index + 1])
        return !validJoin
      }
      if isValidFlagTagCluster && (0xE0020...0xE007F).contains(scalar.value) {
        return false
      }
      return true
    default:
      return false
    }
  }
}
