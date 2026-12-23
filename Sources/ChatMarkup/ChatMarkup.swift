import SwiftUI

/// What a chat message's text shows as, on the Mac and the phone alike: markdown and HTML laid out
/// as blocks (headings, lists, quotes, code, tables and paragraphs) in one attributed text, with
/// inline emphasis, code and links (bare addresses too).
public enum ChatMarkup {
    /// The colors and sizes of the bubble the text sits in.
    public struct Style {
        /// List marks and quotes.
        public var muted: Color
        public var code: Color
        public var codeFill: Color
        /// Behind an agent's name where the message names it.
        public var tagFill: Color
        public var size: CGFloat
        public var codeSize: CGFloat
        /// One line break between blocks, not two: a quote's few lines.
        public var compact: Bool

        public init(muted: Color, code: Color, codeFill: Color, tagFill: Color, size: CGFloat, codeSize: CGFloat, compact: Bool = false) {
            self.muted = muted
            self.code = code
            self.codeFill = codeFill
            self.tagFill = tagFill
            self.size = size
            self.codeSize = codeSize
            self.compact = compact
        }
    }

    public enum Block: Hashable {
        case heading(String), paragraph(String), bullet(String, marker: String, depth: Int = 0), quote(String), code(String)
        case table([[String]])
    }

    /// `attributed` as one text, each agent it names (`names`) as a tag: the agent's mark (`icon`,
    /// by its name), then its name on a soft fill.
    public static func tagged(_ attributed: AttributedString, names: [String], style: Style, icon: (String) -> Image?) -> Text {
        let plain = String(attributed.characters)
        let parts = ChatMention.segments(plain, names: names)
        guard parts.contains(where: { $0.name != nil }) else { return Text(attributed) }
        var result = Text(verbatim: "")
        var offset = plain.startIndex
        for part in parts {
            let end = plain.index(offset, offsetBy: part.text.count)
            guard let lower = AttributedString.Index(offset, within: attributed),
                  let upper = AttributedString.Index(end, within: attributed) else { return Text(attributed) }
            offset = end
            guard let name = part.name else {
                result = Text("\(result)\(AttributedString(attributed[lower..<upper]))")
                continue
            }
            // A space that doesn't break keeps the mark on its name's line.
            if let icon = icon(name) { result = Text("\(result)\(icon)\u{00A0}") }
            var label = AttributedString(name)
            label.font = .system(size: style.size, weight: .semibold)
            label.backgroundColor = style.tagFill
            result = Text("\(result)\(label)")
        }
        return result
    }

    /// One text for the whole message, so a selection runs across its blocks.
    public static func attributed(_ text: String, style: Style) -> AttributedString {
        var out = AttributedString()
        var last: Block?
        for block in blocks(text) {
            if let last {
                let listed = { (b: Block) in if case .bullet = b { true } else { false } }
                out += AttributedString(style.compact || listed(last) && listed(block) ? "\n" : "\n\n")
            }
            var part: AttributedString
            switch block {
            case .heading(let line):
                part = inline(line, style: style)
                part.font = .system(size: style.size, weight: .bold)
            case .paragraph(let line):
                part = inline(line, style: style)
            case .bullet(let line, let marker, let depth):
                var mark = AttributedString(String(repeating: "    ", count: depth) + marker + " ")
                mark.foregroundColor = style.muted
                part = mark + inline(line, style: style)
            case .quote(let line):
                part = AttributedString("▎ ") + inline(line, style: style)
                part.foregroundColor = style.muted
            case .code(let code):
                part = AttributedString(code)
                part.font = .system(size: style.codeSize, design: .monospaced)
                part.foregroundColor = style.code
                part.backgroundColor = style.codeFill
            case .table(let rows):
                part = table(rows, style: style)
            }
            out += part
            last = block
        }
        return out
    }

    /// The blocks of `text`: markdown, with the HTML in it read as markdown too (`markdown(html:)`).
    public static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = [], paragraph: [String] = [], code: [String]?, rows: [[String]] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            if !rows.isEmpty { blocks.append(.table(rows)) }
            paragraph = []; rows = []
        }
        for raw in markdown(html: text).components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let open = code { blocks.append(.code(open.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code?.append(raw); continue }
            if line.isEmpty { flush(); continue }
            let depth = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
            if line.hasPrefix("|") {
                if !paragraph.isEmpty { flush() }
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "|")).components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                // The |---|:--:| row under the header only sets alignment.
                if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy("-:".contains) }) { rows.append(cells) }
                continue
            }
            if !rows.isEmpty { flush() }
            if line.count >= 3, let first = line.first, "-*_".contains(first), line.allSatisfy({ $0 == first || $0 == " " }) {
                flush()
                continue
            }
            if line.hasPrefix("#") {
                flush()
                blocks.append(.heading(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
            } else if let rest = ["- ", "* ", "+ "].first(where: line.hasPrefix).map({ _ in String(line.dropFirst(2)) }) {
                flush()
                if rest.hasPrefix("[ ] ") { blocks.append(.bullet(String(rest.dropFirst(4)), marker: "☐", depth: depth)) }
                else if rest.lowercased().hasPrefix("[x] ") { blocks.append(.bullet(String(rest.dropFirst(4)), marker: "☑", depth: depth)) }
                else { blocks.append(.bullet(rest, marker: depth == 0 ? "•" : "◦", depth: depth)) }
            } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
                      line[line.index(after: dot)...].hasPrefix(" ") {
                flush()
                blocks.append(.bullet(String(line[line.index(dot, offsetBy: 2)...]), marker: String(line[...dot]), depth: depth))
            } else if line.hasPrefix(">") {
                flush()
                blocks.append(.quote(String(line.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else {
                paragraph.append(line)
            }
        }
        if let open = code { blocks.append(.code(open.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    /// A table as monospaced columns padded to their widest cell, the header in bold.
    public static func table(_ rows: [[String]], style: Style) -> AttributedString {
        let cells = rows.map { $0.map { inline($0, style: style) } }
        let columns = cells.map(\.count).max() ?? 0
        let widths = (0..<columns).map { c in cells.map { $0.indices.contains(c) ? $0[c].characters.count : 0 }.max() ?? 0 }
        var out = AttributedString()
        for (r, row) in cells.enumerated() {
            if r > 0 { out += AttributedString("\n") }
            for c in 0..<columns {
                var cell = row.indices.contains(c) ? row[c] : AttributedString()
                cell += AttributedString(String(repeating: " ", count: widths[c] - cell.characters.count + (c < columns - 1 ? 3 : 0)))
                cell.font = .system(size: style.codeSize, weight: r == 0 && rows.count > 1 ? .bold : .regular, design: .monospaced)
                out += cell
            }
        }
        return out
    }

    /// Inline markdown, with bare web addresses made links too.
    public static func inline(_ text: String, style: Style) -> AttributedString {
        var result = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].font = .system(size: style.codeSize, design: .monospaced)
        }
        let plain = String(result.characters)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, let range = Range(match.range, in: plain),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result),
                  result[lower..<upper].link == nil else { continue }
            result[lower..<upper].link = url
        }
        return result
    }
}
