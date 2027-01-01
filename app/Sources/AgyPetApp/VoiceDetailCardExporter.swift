import Foundation
import AppKit

// MARK: - Rich Card Layout Blocks

indirect enum CardContentBlock: Equatable {
    case prose(String)
    case code(language: String, content: String)
    case divider
    case table(headers: [String], rows: [[String]])
    case columns([CardColumn])
}

struct CardColumn: Equatable {
    let title: String
    let blocks: [CardContentBlock]
}

// MARK: - Unified Renderer (Detail Card Panel + PNG/PDF Offscreen Paper)

@MainActor
enum VoiceDetailCardRenderer {

    static func hasWideLayout(_ blocks: [CardContentBlock]) -> Bool {
        blocks.contains { block in
            switch block {
            case .columns, .table:
                return true
            default:
                return false
            }
        }
    }

    static func parseBlocks(_ markdown: String) -> [CardContentBlock] {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        return parseLineSlice(lines)
    }

    private static func parseLineSlice(_ lines: [String]) -> [CardContentBlock] {
        var blocks: [CardContentBlock] = []
        var proseLines: [String] = []
        var i = 0

        func flushProse() {
            let joined = proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.prose(joined))
            }
            proseLines.removeAll(keepingCapacity: true)
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Multi-column block: :::columns / :::col <title> / :::end
            if trimmed.lowercased() == ":::columns" {
                flushProse()
                i += 1
                var cols: [CardColumn] = []
                var currentTitle = ""
                var currentLines: [String] = []
                var hasStartedCol = false

                func flushCol() {
                    if hasStartedCol || !currentLines.isEmpty {
                        let subBlocks = parseLineSlice(currentLines)
                        if !subBlocks.isEmpty || !currentTitle.isEmpty {
                            cols.append(CardColumn(title: currentTitle, blocks: subBlocks))
                        }
                    }
                    currentLines.removeAll(keepingCapacity: true)
                }

                while i < lines.count {
                    let innerTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    let lowerInner = innerTrim.lowercased()
                    if lowerInner == ":::end" {
                        i += 1
                        break
                    }
                    if lowerInner.hasPrefix(":::col") {
                        flushCol()
                        hasStartedCol = true
                        currentTitle = String(innerTrim.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        i += 1
                        continue
                    }
                    currentLines.append(lines[i])
                    i += 1
                }
                flushCol()
                if !cols.isEmpty {
                    blocks.append(.columns(cols))
                }
                continue
            }

            // 2. Fenced code block
            if trimmed.hasPrefix("```") {
                flushProse()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                let content = codeLines.joined(separator: "\n")
                if !content.isEmpty {
                    blocks.append(.code(language: lang, content: content))
                }
                continue
            }

            // 3. Horizontal rule divider: --- / *** / ___
            if isHorizontalRule(trimmed) {
                flushProse()
                blocks.append(.divider)
                i += 1
                continue
            }

            // 4. Markdown table (header row + separator row)
            if i + 1 < lines.count,
               trimmed.contains("|"),
               isTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces)) {
                flushProse()
                let headers = splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowTrim.isEmpty || !rowTrim.contains("|") {
                        break
                    }
                    rows.append(splitTableRow(rowTrim))
                    i += 1
                }
                if !headers.isEmpty {
                    blocks.append(.table(headers: headers, rows: rows))
                }
                continue
            }

            proseLines.append(line)
            i += 1
        }
        flushProse()
        return blocks
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        let chars = Set(stripped)
        return chars.count == 1 && (chars.contains("-") || chars.contains("*") || chars.contains("_"))
    }

    private static func isTableSeparator(_ trimmed: String) -> Bool {
        guard trimmed.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ trimmed: String) -> [String] {
        var s = trimmed
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // MARK: - Question vs Answer / Illegible Styled Attributed String

    static func answerFont(size: CGFloat = 14.0) -> NSFont {
        if let kaitiBold = NSFont(name: "Kaiti SC Bold", size: size) {
            return kaitiBold
        }
        if let stkaiti = NSFont(name: "STKaiti", size: size) {
            return stkaiti
        }
        let base = NSFont.systemFont(ofSize: max(13.0, size - 0.5), weight: .bold)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: base.pointSize) {
            return rounded
        }
        return base
    }

    static func answerForegroundColor(printableLight: Bool) -> NSColor {
        if printableLight {
            return NSColor(calibratedRed: 0.788, green: 0.165, blue: 0.165, alpha: 1.0) // #C92A2A
        }
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(calibratedRed: 1.0, green: 0.482, blue: 0.447, alpha: 1.0) // #FF7B72
                : NSColor(calibratedRed: 0.788, green: 0.165, blue: 0.165, alpha: 1.0) // #C92A2A
        }
    }

    static func answerBackgroundColor(printableLight: Bool) -> NSColor {
        if printableLight {
            return NSColor(calibratedRed: 0.996, green: 0.949, blue: 0.949, alpha: 1.0) // #FEF2F2
        }
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(calibratedRed: 1.0, green: 0.482, blue: 0.447, alpha: 0.16)
                : NSColor(calibratedRed: 0.996, green: 0.949, blue: 0.949, alpha: 1.0)
        }
    }

    static func illegibleForegroundColor(printableLight: Bool) -> NSColor {
        if printableLight {
            return NSColor(calibratedRed: 0.706, green: 0.325, blue: 0.035, alpha: 1.0) // #B45309
        }
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(calibratedRed: 0.984, green: 0.749, blue: 0.141, alpha: 1.0) // #FBBF24
                : NSColor(calibratedRed: 0.706, green: 0.325, blue: 0.035, alpha: 1.0) // #B45309
        }
    }

    static func illegibleBackgroundColor(printableLight: Bool) -> NSColor {
        if printableLight {
            return NSColor(calibratedRed: 0.996, green: 0.953, blue: 0.780, alpha: 1.0) // #FEF3C7
        }
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(calibratedRed: 0.984, green: 0.749, blue: 0.141, alpha: 0.18)
                : NSColor(calibratedRed: 0.996, green: 0.953, blue: 0.780, alpha: 1.0)
        }
    }

    static func questionForegroundColor(printableLight: Bool) -> NSColor {
        printableLight
            ? NSColor(calibratedRed: 0.102, green: 0.122, blue: 0.169, alpha: 1.0) // #1A1F2B
            : .labelColor
    }

    static func styledProseAttributedString(_ text: String, printableLight: Bool = false) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let basePara = NSMutableParagraphStyle()
        basePara.lineSpacing = 4.5
        basePara.paragraphSpacing = 4.0

        let qColor = questionForegroundColor(printableLight: printableLight)
        let aColor = answerForegroundColor(printableLight: printableLight)
        let aBg = answerBackgroundColor(printableLight: printableLight)
        let wColor = illegibleForegroundColor(printableLight: printableLight)
        let wBg = illegibleBackgroundColor(printableLight: printableLight)
        let codeFg: NSColor = printableLight
            ? NSColor(calibratedRed: 0.114, green: 0.306, blue: 0.847, alpha: 1.0)
            : CompanionStudioTheme.primary
        let codeBg: NSColor = printableLight
            ? NSColor(calibratedRed: 0.945, green: 0.961, blue: 0.976, alpha: 1.0)
            : CompanionStudioTheme.codeSurface

        let lines = text.components(separatedBy: .newlines)
        for (idx, rawLine) in lines.enumerated() {
            var line = rawLine
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            var baseFont = NSFont.systemFont(ofSize: 13.0, weight: .regular)
            var lineColor = qColor
            let para = (basePara.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()

            if trimmed.hasPrefix("#### ") {
                line = String(trimmed.dropFirst(5))
                baseFont = NSFont.systemFont(ofSize: 13.0, weight: .bold)
                para.paragraphSpacingBefore = 6.0
                para.paragraphSpacing = 3.0
            } else if trimmed.hasPrefix("### ") {
                line = String(trimmed.dropFirst(4))
                baseFont = NSFont.systemFont(ofSize: 13.6, weight: .bold)
                para.paragraphSpacingBefore = 6.0
                para.paragraphSpacing = 3.0
            } else if trimmed.hasPrefix("## ") {
                line = String(trimmed.dropFirst(3))
                baseFont = NSFont.systemFont(ofSize: 14.2, weight: .bold)
                para.paragraphSpacingBefore = 8.0
                para.paragraphSpacing = 4.0
            } else if trimmed.hasPrefix("# ") {
                line = String(trimmed.dropFirst(2))
                baseFont = NSFont.systemFont(ofSize: 15.2, weight: .bold)
                para.paragraphSpacingBefore = 8.0
                para.paragraphSpacing = 4.0
            } else if trimmed.hasPrefix("> ") {
                line = "│ " + String(trimmed.dropFirst(2))
                lineColor = printableLight
                    ? NSColor(calibratedRed: 0.28, green: 0.33, blue: 0.41, alpha: 1.0)
                    : .secondaryLabelColor
                para.headIndent = 10.0
            }

            let lineAttr = NSMutableAttributedString(
                string: line,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: lineColor,
                    .paragraphStyle: para
                ]
            )

            // 1. Illegible callouts: [[看不清：...]] and 【看不清：...】
            replacePattern(#"\[\[(看不清[：:][^\]]+)\]\]|【(看不清[：:][^】]+)】"#, in: lineAttr) { match in
                let r1 = match.range(at: 1)
                let r2 = match.range(at: 2)
                let innerRange = r1.location != NSNotFound ? r1 : r2
                let inner = (lineAttr.string as NSString).substring(with: innerRange)
                return NSAttributedString(string: " ⚠ \(inner) ", attributes: [
                    .font: NSFont.systemFont(ofSize: 12.2, weight: .semibold),
                    .foregroundColor: wColor,
                    .backgroundColor: wBg,
                    .paragraphStyle: para
                ])
            }

            // 2. Answers: ==answer== (Kaiti SC Bold + red/coral + subtle blush highlight)
            replacePattern(#"==([^=\n]+)=="#, in: lineAttr) { match in
                let inner = (lineAttr.string as NSString).substring(with: match.range(at: 1))
                return NSAttributedString(string: " \(inner) ", attributes: [
                    .font: answerFont(size: max(13.8, baseFont.pointSize + 1.0)),
                    .foregroundColor: aColor,
                    .backgroundColor: aBg,
                    .paragraphStyle: para
                ])
            }

            // 3. Inline `code`
            replacePattern(#"`([^`]+)`"#, in: lineAttr) { match in
                let inner = (lineAttr.string as NSString).substring(with: match.range(at: 1))
                return NSAttributedString(string: " \(inner) ", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11.8, weight: .medium),
                    .foregroundColor: codeFg,
                    .backgroundColor: codeBg,
                    .paragraphStyle: para
                ])
            }

            // 4. **bold**
            replacePattern(#"\*\*([^*]+)\*\*"#, in: lineAttr) { match in
                let inner = (lineAttr.string as NSString).substring(with: match.range(at: 1))
                return NSAttributedString(string: inner, attributes: [
                    .font: NSFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold),
                    .foregroundColor: lineColor,
                    .paragraphStyle: para
                ])
            }

            result.append(lineAttr)
            if idx < lines.count - 1 {
                result.append(NSAttributedString(string: "\n"))
            }
        }
        return result
    }

    private static func replacePattern(_ pattern: String, in attr: NSMutableAttributedString, transform: (NSTextCheckingResult) -> NSAttributedString) {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return }
        let matches = rx.matches(in: attr.string, range: NSRange(location: 0, length: attr.length)).reversed()
        for m in matches {
            attr.replaceCharacters(in: m.range, with: transform(m))
        }
    }

    static func highlightedCodeAttributedString(_ code: String, printableLight: Bool = false) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3.5
        let baseFont = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)
        let baseFg: NSColor = printableLight
            ? NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.23, alpha: 1.0)
            : .labelColor
        let attr = NSMutableAttributedString(string: code, attributes: [
            .font: baseFont,
            .foregroundColor: baseFg,
            .paragraphStyle: para
        ])
        let fullRange = NSRange(location: 0, length: attr.length)
        let numColor: NSColor = printableLight ? NSColor(calibratedRed: 0.71, green: 0.33, blue: 0.04, alpha: 1.0) : CompanionStudioTheme.amber
        let kwColor: NSColor = printableLight ? NSColor(calibratedRed: 0.11, green: 0.31, blue: 0.85, alpha: 1.0) : CompanionStudioTheme.primary
        let strColor: NSColor = printableLight ? NSColor(calibratedRed: 0.08, green: 0.50, blue: 0.24, alpha: 1.0) : CompanionStudioTheme.emerald
        let cmColor: NSColor = printableLight ? NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0) : .secondaryLabelColor

        if let numRx = try? NSRegularExpression(pattern: #"\b\d+(?:\.\d+)?\b"#) {
            for m in numRx.matches(in: code, range: fullRange) {
                attr.addAttribute(.foregroundColor, value: numColor, range: m.range)
            }
        }
        let kwPattern = #"\b(?:func|let|var|struct|class|enum|return|if|else|for|while|guard|async|await|import|def|const|export|from|SELECT|FROM|WHERE|kubectl|redis-cli|docker|git|curl|grep|awk|sed|go|swift|python3)\b"#
        if let kwRx = try? NSRegularExpression(pattern: kwPattern) {
            for m in kwRx.matches(in: code, range: fullRange) {
                attr.addAttributes([
                    .foregroundColor: kwColor,
                    .font: NSFont.monospacedSystemFont(ofSize: 12.0, weight: .semibold)
                ], range: m.range)
            }
        }
        if let strRx = try? NSRegularExpression(pattern: #""[^"\\]*(?:\\.[^"\\]*)*"|'[^'\\]*(?:\\.[^'\\]*)*'"#) {
            for m in strRx.matches(in: code, range: fullRange) {
                attr.addAttribute(.foregroundColor, value: strColor, range: m.range)
            }
        }
        if let cmRx = try? NSRegularExpression(pattern: #"(?:^|\s)(?:#|//).*$"#, options: .anchorsMatchLines) {
            for m in cmRx.matches(in: code, range: fullRange) {
                attr.addAttribute(.foregroundColor, value: cmColor, range: m.range)
            }
        }
        return attr
    }
}

// MARK: - 4-Format Zero-Dependency Exporter (PNG / PDF / HTML / Markdown)

@MainActor
enum VoiceDetailCardExporter {
    enum Format: String {
        case png
        case pdf
        case html
        case markdown = "md"
    }

    static func suggestedFilename(title: String, ext: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = trimmed.components(separatedBy: invalid).joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        let stem = cleaned.isEmpty ? "agy-pet-note" : String(cleaned.prefix(48))
        return "\(stem).\(ext)"
    }

    // MARK: 1. Markdown (.md)

    static func exportMarkdown(card: VoiceDetailCard) -> Data {
        var out: [String] = []
        let title = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        out.append("# \(title.isEmpty ? "详细笔记" : title)")
        out.append("")

        let summary = card.voiceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty && summary != body {
            out.append("> 语音摘要：\(summary)")
            out.append("")
        }

        let source = body.isEmpty ? summary : body
        let blocks = VoiceDetailCardRenderer.parseBlocks(source)
        out.append(renderBlocksAsMarkdown(blocks))
        return Data(out.joined(separator: "\n").utf8)
    }

    private static func renderBlocksAsMarkdown(_ blocks: [CardContentBlock]) -> String {
        var parts: [String] = []
        for block in blocks {
            switch block {
            case .prose(let text):
                parts.append(cleanMarkersForMarkdown(text))
            case .code(let lang, let code):
                parts.append("```\(lang)\n\(code)\n```")
            case .divider:
                parts.append("---")
            case .table(let headers, let rows):
                let headerLine = "| " + headers.map(cleanMarkersForMarkdown).joined(separator: " | ") + " |"
                let sepLine = "| " + headers.map { _ in "---" }.joined(separator: " | ") + " |"
                let rowLines = rows.map { row in
                    "| " + row.map(cleanMarkersForMarkdown).joined(separator: " | ") + " |"
                }
                parts.append(([headerLine, sepLine] + rowLines).joined(separator: "\n"))
            case .columns(let cols):
                for col in cols {
                    if !col.title.isEmpty {
                        parts.append("## \(col.title)")
                    }
                    parts.append(renderBlocksAsMarkdown(col.blocks))
                }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private static func cleanMarkersForMarkdown(_ text: String) -> String {
        var s = text
        if let ansRx = try? NSRegularExpression(pattern: #"==([^=\n]+)=="#) {
            s = ansRx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "**【答】$1**")
        }
        if let wRx = try? NSRegularExpression(pattern: #"\[\[(看不清[：:][^\]]+)\]\]|【(看不清[：:][^】]+)】"#) {
            s = wRx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "> ⚠️ $1$2")
        }
        return s
    }

    // MARK: 2. Self-Contained HTML (.html)

    static func exportHTML(card: VoiceDetailCard) -> Data {
        let rawTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "详细笔记" : rawTitle
        let summary = card.voiceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = body.isEmpty ? summary : body
        let blocks = VoiceDetailCardRenderer.parseBlocks(source)

        let summaryHTML = (!summary.isEmpty && summary != body)
            ? "<div class=\"summary\"><strong>语音摘要：</strong>\(escapeHTML(summary))</div>"
            : ""

        let html = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>\(escapeHTML(title))</title>
<style>
  body { font-family: "PingFang SC", -apple-system, BlinkMacSystemFont, sans-serif; background: #f8fafc; color: #1a1f2b; margin: 0; padding: 32px; line-height: 1.65; }
  .paper { max-width: 820px; margin: 0 auto; background: #ffffff; border: 1px solid #e2e8f0; border-radius: 14px; padding: 28px 32px; box-shadow: 0 8px 30px rgba(15, 23, 42, 0.06); }
  h1.doc-title { font-size: 20px; margin: 0 0 12px; color: #0f172a; }
  .legend { font-size: 12px; color: #64748b; margin-bottom: 18px; display: flex; gap: 14px; flex-wrap: wrap; }
  .summary { background: #eff6ff; border: 1px solid #bfdbfe; border-radius: 10px; padding: 10px 14px; font-size: 13px; margin-bottom: 18px; }
  .prose p { margin: 4px 0; font-size: 14px; }
  .prose h1 { font-size: 18px; margin: 14px 0 6px; }
  .prose h2 { font-size: 16px; margin: 12px 0 6px; }
  .prose h3 { font-size: 15px; margin: 10px 0 4px; }
  .prose h4 { font-size: 14px; margin: 8px 0 4px; font-weight: 700; color: #0f172a; }
  .prose blockquote { margin: 6px 0; padding-left: 10px; border-left: 3px solid #cbd5e1; color: #475569; }
  .answer { font-family: "Kaiti SC", "STKaiti", "Songti SC", serif; font-weight: 700; color: #c92a2a; background: #fef2f2; padding: 1px 6px; border-radius: 4px; }
  .illegible { font-size: 12.5px; font-weight: 600; color: #b45309; background: #fef3c7; border: 1px solid #fcd34d; padding: 1px 6px; border-radius: 4px; }
  code.inline { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12.5px; color: #1d4ed8; background: #f1f5f9; padding: 1px 5px; border-radius: 4px; }
  pre.code-block { background: #f8fafc; border: 1px solid #e2e8f0; border-radius: 10px; padding: 12px 14px; overflow-x: auto; font-size: 12.5px; }
  hr.divider { border: none; border-top: 1px solid #e2e8f0; margin: 14px 0; }
  .columns { display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 18px; margin: 12px 0; }
  .col { border: 1px solid #e2e8f0; border-radius: 10px; padding: 14px 16px; background: #fcfdff; }
  .col-title { font-size: 13px; font-weight: 700; color: #1e40af; border-bottom: 1px solid #dbeafe; padding-bottom: 6px; margin-bottom: 10px; }
  table { width: 100%; border-collapse: collapse; margin: 12px 0; font-size: 13px; }
  th, td { border: 1px solid #cbd5e1; padding: 7px 10px; text-align: left; }
  th { background: #f1f5f9; font-weight: 600; }
  @media print { body { background: #fff; padding: 0; } .paper { border: none; box-shadow: none; padding: 12px; } }
</style>
</head>
<body>
  <div class="paper">
    <h1 class="doc-title">\(escapeHTML(title))</h1>
    <div class="legend">
      <span>题目：正文</span>
      <span>答案：<span class="answer">楷体红色</span></span>
      <span>提示：<span class="illegible">⚠ 看不清标注</span></span>
    </div>
    \(summaryHTML)
    \(renderBlocksAsHTML(blocks))
  </div>
</body>
</html>
"""
        return Data(html.utf8)
    }

    private static func renderBlocksAsHTML(_ blocks: [CardContentBlock]) -> String {
        var out: [String] = []
        for block in blocks {
            switch block {
            case .prose(let text):
                out.append("<div class=\"prose\">\(renderProseAsHTML(text))</div>")
            case .code(let lang, let code):
                let langAttr = lang.isEmpty ? "" : " data-lang=\"\(escapeHTML(lang))\""
                out.append("<pre class=\"code-block\"\(langAttr)><code>\(escapeHTML(code))</code></pre>")
            case .divider:
                out.append("<hr class=\"divider\" />")
            case .table(let headers, let rows):
                let th = headers.map { "<th>\(renderInlineHTML($0))</th>" }.joined()
                let trs = rows.map { row in
                    "<tr>" + row.map { "<td>\(renderInlineHTML($0))</td>" }.joined() + "</tr>"
                }.joined()
                out.append("<table><thead><tr>\(th)</tr></thead><tbody>\(trs)</tbody></table>")
            case .columns(let cols):
                let colsHTML = cols.map { col in
                    let titleHTML = col.title.isEmpty ? "" : "<div class=\"col-title\">\(escapeHTML(col.title))</div>"
                    return "<div class=\"col\">\(titleHTML)\(renderBlocksAsHTML(col.blocks))</div>"
                }.joined()
                out.append("<div class=\"columns\">\(colsHTML)</div>")
            }
        }
        return out.joined(separator: "\n")
    }

    private static func renderProseAsHTML(_ text: String) -> String {
        text.components(separatedBy: "\n").map { raw -> String in
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return "<div style=\"height:6px\"></div>" }
            if t.hasPrefix("#### ") { return "<h4>\(renderInlineHTML(String(t.dropFirst(5))))</h4>" }
            if t.hasPrefix("### ") { return "<h3>\(renderInlineHTML(String(t.dropFirst(4))))</h3>" }
            if t.hasPrefix("## ") { return "<h2>\(renderInlineHTML(String(t.dropFirst(3))))</h2>" }
            if t.hasPrefix("# ") { return "<h1>\(renderInlineHTML(String(t.dropFirst(2))))</h1>" }
            if t.hasPrefix("> ") { return "<blockquote>\(renderInlineHTML(String(t.dropFirst(2))))</blockquote>" }
            return "<p>\(renderInlineHTML(raw))</p>"
        }.joined(separator: "\n")
    }

    private static func renderInlineHTML(_ raw: String) -> String {
        var s = escapeHTML(raw)
        if let wRx = try? NSRegularExpression(pattern: #"\[\[(看不清[：:][^\]]+)\]\]|【(看不清[：:][^】]+)】"#) {
            s = wRx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "<span class=\"illegible\">⚠ $1$2</span>")
        }
        if let aRx = try? NSRegularExpression(pattern: #"==([^=\n]+)=="#) {
            s = aRx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "<span class=\"answer\">$1</span>")
        }
        if let cRx = try? NSRegularExpression(pattern: #"`([^`]+)`"#) {
            s = cRx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "<code class=\"inline\">$1</code>")
        }
        if let bRx = try? NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#) {
            s = bRx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "<strong>$1</strong>")
        }
        return s
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: 3. Full-Length 2x Retina PNG & 4. Vector PDF

    static func exportPNG(card: VoiceDetailCard, characterName: String, width: CGFloat = 780) -> Data? {
        let paper = buildPrintablePaperView(card: card, characterName: characterName, width: width)
        let size = paper.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }

        let scale: CGFloat = 2.0
        let pxW = Int(ceil(size.width * scale))
        let pxH = Int(ceil(size.height * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = size

        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        paper.displayIgnoringOpacity(paper.bounds, in: ctx)
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        return rep.representation(using: .png, properties: [:])
    }

    static func exportPDF(card: VoiceDetailCard, characterName: String, width: CGFloat = 780) -> Data? {
        let paper = buildPrintablePaperView(card: card, characterName: characterName, width: width)
        guard paper.bounds.width > 0, paper.bounds.height > 0 else { return nil }
        return paper.dataWithPDF(inside: paper.bounds)
    }

    private static func buildPrintablePaperView(card: VoiceDetailCard, characterName: String, width: CGFloat) -> NSView {
        let pad: CGFloat = 28
        let innerW = width - pad * 2
        let paper = FlippedDocumentHostView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        paper.wantsLayer = true
        paper.layer?.backgroundColor = NSColor.white.cgColor
        paper.appearance = NSAppearance(named: .aqua)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let rawTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleField = NSTextField(wrappingLabelWithString: rawTitle.isEmpty ? "结构化详情卡" : rawTitle)
        titleField.font = .systemFont(ofSize: 19, weight: .bold)
        titleField.textColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
        titleField.preferredMaxLayoutWidth = innerW
        stack.addArrangedSubview(titleField)
        titleField.widthAnchor.constraint(equalToConstant: innerW).isActive = true

        // Legend bar: clearly identifies font/color difference
        let legend = NSTextField(wrappingLabelWithString: "")
        let legendAttr = NSMutableAttributedString(string: "\(characterName)笔记  ·  题目：正文  ·  答案：", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0)
        ])
        legendAttr.append(NSAttributedString(string: " 楷体红色 ", attributes: [
            .font: VoiceDetailCardRenderer.answerFont(size: 13.0),
            .foregroundColor: VoiceDetailCardRenderer.answerForegroundColor(printableLight: true),
            .backgroundColor: VoiceDetailCardRenderer.answerBackgroundColor(printableLight: true)
        ]))
        legendAttr.append(NSAttributedString(string: "  ·  模糊：", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0)
        ]))
        legendAttr.append(NSAttributedString(string: " ⚠ 看不清标注 ", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: VoiceDetailCardRenderer.illegibleForegroundColor(printableLight: true),
            .backgroundColor: VoiceDetailCardRenderer.illegibleBackgroundColor(printableLight: true)
        ]))
        legend.attributedStringValue = legendAttr
        legend.preferredMaxLayoutWidth = innerW
        stack.addArrangedSubview(legend)
        legend.widthAnchor.constraint(equalToConstant: innerW).isActive = true

        let summary = card.voiceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty && summary != body {
            let box = makePaperBox(
                fill: NSColor(calibratedRed: 0.937, green: 0.965, blue: 1.0, alpha: 1.0),
                border: NSColor(calibratedRed: 0.749, green: 0.859, blue: 0.996, alpha: 1.0)
            )
            let lbl = NSTextField(wrappingLabelWithString: "语音摘要：\(summary)")
            lbl.font = .systemFont(ofSize: 12.5, weight: .medium)
            lbl.textColor = NSColor(calibratedRed: 0.12, green: 0.25, blue: 0.69, alpha: 1.0)
            lbl.preferredMaxLayoutWidth = innerW - 24
            lbl.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(lbl)
            NSLayoutConstraint.activate([
                lbl.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
                lbl.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
                lbl.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
                lbl.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9)
            ])
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }

        let source = body.isEmpty ? summary : body
        let blocks = VoiceDetailCardRenderer.parseBlocks(source)
        appendPrintableBlocks(blocks, into: stack, width: innerW)

        paper.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: paper.leadingAnchor, constant: pad),
            stack.trailingAnchor.constraint(equalTo: paper.trailingAnchor, constant: -pad),
            stack.topAnchor.constraint(equalTo: paper.topAnchor, constant: pad),
            stack.bottomAnchor.constraint(equalTo: paper.bottomAnchor, constant: -pad)
        ])

        paper.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        paper.layoutSubtreeIfNeeded()
        let height = max(160, ceil(stack.fittingSize.height) + pad * 2)
        paper.frame = NSRect(x: 0, y: 0, width: width, height: height)
        paper.layoutSubtreeIfNeeded()
        return paper
    }

    private static func appendPrintableBlocks(_ blocks: [CardContentBlock], into stack: NSStackView, width: CGFloat) {
        for block in blocks {
            switch block {
            case .prose(let text):
                let tf = NSTextField(wrappingLabelWithString: "")
                tf.attributedStringValue = VoiceDetailCardRenderer.styledProseAttributedString(text, printableLight: true)
                tf.preferredMaxLayoutWidth = width
                stack.addArrangedSubview(tf)
                tf.widthAnchor.constraint(equalToConstant: width).isActive = true

            case .divider:
                let rule = NSView()
                rule.wantsLayer = true
                rule.layer?.backgroundColor = NSColor(calibratedRed: 0.886, green: 0.910, blue: 0.941, alpha: 1.0).cgColor
                rule.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(rule)
                rule.widthAnchor.constraint(equalToConstant: width).isActive = true
                rule.heightAnchor.constraint(equalToConstant: 1.0).isActive = true

            case .code(let lang, let code):
                let box = makePaperBox(
                    fill: NSColor(calibratedRed: 0.973, green: 0.980, blue: 0.988, alpha: 1.0),
                    border: NSColor(calibratedRed: 0.886, green: 0.910, blue: 0.941, alpha: 1.0)
                )
                let langLbl = NSTextField(labelWithString: lang.isEmpty ? "CODE" : lang.uppercased())
                langLbl.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
                langLbl.textColor = NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0)
                let codeLbl = NSTextField(wrappingLabelWithString: "")
                codeLbl.attributedStringValue = VoiceDetailCardRenderer.highlightedCodeAttributedString(code, printableLight: true)
                codeLbl.preferredMaxLayoutWidth = width - 24
                let inner = NSStackView(views: [langLbl, codeLbl])
                inner.orientation = .vertical
                inner.alignment = .leading
                inner.spacing = 4
                inner.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(inner)
                NSLayoutConstraint.activate([
                    inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
                    inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
                    inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
                    inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10)
                ])
                stack.addArrangedSubview(box)
                box.widthAnchor.constraint(equalToConstant: width).isActive = true

            case .table(let headers, let rows):
                let grid = makePrintableTableView(headers: headers, rows: rows, width: width)
                stack.addArrangedSubview(grid)
                grid.widthAnchor.constraint(equalToConstant: width).isActive = true

            case .columns(let cols):
                guard !cols.isEmpty else { continue }
                let gap: CGFloat = 14
                let colW = floor((width - gap * CGFloat(cols.count - 1)) / CGFloat(cols.count))
                let rowStack = NSStackView()
                rowStack.orientation = .horizontal
                rowStack.alignment = .top
                rowStack.spacing = gap
                rowStack.translatesAutoresizingMaskIntoConstraints = false

                for col in cols {
                    let colBox = makePaperBox(
                        fill: NSColor(calibratedRed: 0.988, green: 0.992, blue: 1.0, alpha: 1.0),
                        border: NSColor(calibratedRed: 0.859, green: 0.918, blue: 0.996, alpha: 1.0)
                    )
                    let colStack = NSStackView()
                    colStack.orientation = .vertical
                    colStack.alignment = .leading
                    colStack.spacing = 8
                    colStack.translatesAutoresizingMaskIntoConstraints = false
                    let innerColW = max(120, colW - 24)
                    if !col.title.isEmpty {
                        let tLbl = NSTextField(wrappingLabelWithString: col.title)
                        tLbl.font = .systemFont(ofSize: 13.0, weight: .bold)
                        tLbl.textColor = NSColor(calibratedRed: 0.118, green: 0.251, blue: 0.686, alpha: 1.0)
                        tLbl.preferredMaxLayoutWidth = innerColW
                        colStack.addArrangedSubview(tLbl)
                        tLbl.widthAnchor.constraint(equalToConstant: innerColW).isActive = true
                    }
                    appendPrintableBlocks(col.blocks, into: colStack, width: innerColW)
                    colBox.addSubview(colStack)
                    NSLayoutConstraint.activate([
                        colStack.leadingAnchor.constraint(equalTo: colBox.leadingAnchor, constant: 12),
                        colStack.trailingAnchor.constraint(equalTo: colBox.trailingAnchor, constant: -12),
                        colStack.topAnchor.constraint(equalTo: colBox.topAnchor, constant: 10),
                        colStack.bottomAnchor.constraint(equalTo: colBox.bottomAnchor, constant: -10),
                        colBox.widthAnchor.constraint(equalToConstant: colW)
                    ])
                    rowStack.addArrangedSubview(colBox)
                }
                stack.addArrangedSubview(rowStack)
                rowStack.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
        }
    }

    private static func makePrintableTableView(headers: [String], rows: [[String]], width: CGFloat) -> NSView {
        let colCount = max(1, headers.count)
        let cellW = floor(width / CGFloat(colCount))
        let outer = NSStackView()
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 0
        outer.wantsLayer = true
        outer.layer?.borderWidth = 1.0
        outer.layer?.borderColor = NSColor(calibratedRed: 0.796, green: 0.835, blue: 0.882, alpha: 1.0).cgColor
        outer.layer?.cornerRadius = 6
        outer.layer?.masksToBounds = true
        outer.translatesAutoresizingMaskIntoConstraints = false

        func makeRow(_ cells: [String], isHeader: Bool) -> NSView {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .top
            row.spacing = 0
            row.wantsLayer = true
            row.layer?.backgroundColor = isHeader
                ? NSColor(calibratedRed: 0.945, green: 0.961, blue: 0.976, alpha: 1.0).cgColor
                : NSColor.white.cgColor
            for cIdx in 0..<colCount {
                let text = cIdx < cells.count ? cells[cIdx] : ""
                let tf = NSTextField(wrappingLabelWithString: "")
                let attr = VoiceDetailCardRenderer.styledProseAttributedString(text, printableLight: true)
                if isHeader {
                    let boldAttr = NSMutableAttributedString(attributedString: attr)
                    boldAttr.addAttribute(.font, value: NSFont.systemFont(ofSize: 12.5, weight: .semibold), range: NSRange(location: 0, length: boldAttr.length))
                    tf.attributedStringValue = boldAttr
                } else {
                    tf.attributedStringValue = attr
                }
                tf.preferredMaxLayoutWidth = max(60, cellW - 14)
                let cellBox = NSView()
                cellBox.translatesAutoresizingMaskIntoConstraints = false
                tf.translatesAutoresizingMaskIntoConstraints = false
                cellBox.addSubview(tf)
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: cellBox.leadingAnchor, constant: 7),
                    tf.trailingAnchor.constraint(equalTo: cellBox.trailingAnchor, constant: -7),
                    tf.topAnchor.constraint(equalTo: cellBox.topAnchor, constant: 6),
                    tf.bottomAnchor.constraint(equalTo: cellBox.bottomAnchor, constant: -6),
                    cellBox.widthAnchor.constraint(equalToConstant: cellW)
                ])
                row.addArrangedSubview(cellBox)
            }
            return row
        }

        outer.addArrangedSubview(makeRow(headers, isHeader: true))
        for r in rows {
            outer.addArrangedSubview(makeRow(r, isHeader: false))
        }
        return outer
    }

    private static func makePaperBox(fill: NSColor, border: NSColor) -> NSView {
        let box = FlippedDocumentHostView()
        box.wantsLayer = true
        box.layer?.backgroundColor = fill.cgColor
        box.layer?.borderColor = border.cgColor
        box.layer?.borderWidth = 1.0
        box.layer?.cornerRadius = 8.0
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }
}
