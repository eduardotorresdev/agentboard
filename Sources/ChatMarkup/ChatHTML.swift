import Foundation

extension ChatMarkup {
    /// `text` with the HTML an agent wrote in it as the markdown `blocks` reads, so both go through
    /// one engine: emphasis, links, pictures (as links), code, headings, lists, quotes, tables and
    /// paragraphs. Inside an HTML block white space folds as a browser's does. Markdown code
    /// (fences, backticks), tags it doesn't know (`Array<String>`) and tags that never close stay as written.
    public static func markdown(html text: String) -> String {
        guard text.contains("<"), let pieces else { return text }
        let lower = text.lowercased()
        var out = "", cursor = text.startIndex
        /// Open block elements: text inside them is HTML's, outside it is markdown's.
        var open = 0
        /// A list item's mark was just written: what follows stays on its line.
        var marker = false
        /// Open lists (nil for bullets, an ordered one's next number), links (their address) and quotes (where they start in `out`).
        var lists: [Int?] = [], links: [String?] = [], quotes: [Int] = []

        func raw(_ piece: some StringProtocol) {
            marker = false
            out += piece
        }
        func write(_ piece: Substring) {
            guard open > 0 else { return out += piece }
            let words = piece.split(whereSeparator: \.isWhitespace)
            if !words.isEmpty { marker = false }
            if piece.first?.isWhitespace == true, let last = out.last, !last.isWhitespace { out += " " }
            out += words.joined(separator: " ")
            if piece.last?.isWhitespace == true, !words.isEmpty { out += " " }
        }
        func line() {
            guard !marker else { return }
            while out.last == " " { out.removeLast() }
            if let last = out.last, !last.isNewline { out += "\n" }
        }
        func gap() {
            line()
            if !marker, !out.isEmpty, !out.hasSuffix("\n\n") { out += "\n" }
        }

        for match in pieces.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), range.lowerBound >= cursor else { continue }
            write(text[cursor..<range.lowerBound])
            cursor = range.upperBound
            guard let named = Range(match.range(at: 2), in: text) else {
                // Markdown code stays as written; comments and the doctype go.
                if text[range].hasPrefix("`") { raw(text[range]) }
                continue
            }
            let name = text[named].lowercased(), closing = match.range(at: 1).length > 0
            let attributes = Range(match.range(at: 3), in: text).map { String(text[$0]) } ?? ""
            guard void.contains(name) || known.contains(name) && lower.contains("</\(name)>") else {
                raw(text[range])
                continue
            }
            if containers.contains(name) { open = max(0, open + (closing ? -1 : 1)) }
            switch name {
            case "br":
                while out.last == " " { out.removeLast() }
                out += "\n"
            case "hr":
                gap(); raw("---"); gap()
            case "img":
                if let source = attribute("src", in: attributes) { raw("[\(attribute("alt", in: attributes) ?? "image")](\(source))") }
            case "a":
                if closing {
                    if let address = links.popLast() ?? nil { raw("](\(address))") }
                } else {
                    let address = attribute("href", in: attributes)
                    links.append(address)
                    if address != nil { raw("[") }
                }
            case "code", "kbd", "samp", "tt", "pre", "script", "style", "head":
                // What they hold isn't markup: taken whole, up to where they close.
                guard !closing, let end = text.range(of: "</\(name)>", options: .caseInsensitive, range: cursor..<text.endIndex) else { continue }
                let content = unescaped(text[cursor..<end.lowerBound].replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
                cursor = end.upperBound
                if name == "pre" {
                    gap(); raw("```\n" + content.trimmingCharacters(in: .newlines) + "\n```"); gap()
                } else if !["script", "style", "head"].contains(name) {
                    let ticks = content.contains("`") ? "``" : "`"
                    raw(ticks + content + ticks)
                }
            case "ul", "ol":
                if closing { lists.removeLast(lists.isEmpty ? 0 : 1) }
                if lists.isEmpty { gap() } else { line() }
                if !closing { lists.append(name == "ol" ? 1 : nil) }
            case "li":
                guard !closing else { continue }
                marker = false
                line()
                out += String(repeating: "  ", count: max(lists.count - 1, 0))
                if let number = lists.last ?? nil {
                    out += "\(number). "
                    lists[lists.count - 1] = number + 1
                } else {
                    out += "- "
                }
                marker = true
            case "blockquote":
                if !closing {
                    gap()
                    quotes.append(out.utf8.count)
                } else if let start = quotes.popLast() {
                    line()
                    let from = out.utf8.index(out.startIndex, offsetBy: min(start, out.utf8.count))
                    out.replaceSubrange(from..., with: out[from...].split(whereSeparator: \.isNewline).map { "> " + $0 }.joined(separator: "\n"))
                    gap()
                }
            case "h1", "h2", "h3", "h4", "h5", "h6":
                gap()
                if !closing { raw(String(repeating: "#", count: Int(name.dropFirst()) ?? 1) + " ") }
            case "tr":
                if !closing { line(); raw("|") }
            case "td", "th":
                if !closing { out += " "; continue }
                while out.last == " " { out.removeLast() }
                out += " |"
            default:
                if let mark = marks[name] { raw(mark) } else if breaks.contains(name) { gap() }
                // The rest (span, u, a table's sections) only hold text.
            }
        }
        write(text[cursor...])
        return out
    }

    /// Markdown code (kept as written), comments and the doctype (dropped), and tags: whether it closes, its name, its attributes.
    private static let pieces = try? NSRegularExpression(
        pattern: #"```.*?(?:```|\z)|`[^`\n]*`|<!--.*?-->|<!doctype[^>]*>|<(/?)([a-z][a-z0-9]*)(\s[^<>]*)?/?>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let marks = ["b": "**", "strong": "**", "i": "*", "em": "*", "s": "~~", "del": "~~", "strike": "~~"]
    /// Blocks that stand apart from what is around them.
    private static let breaks: Set = ["p", "div", "section", "article", "header", "footer", "main", "nav", "aside", "details", "summary",
                                      "figure", "figcaption", "table", "caption", "dl", "dt", "dd", "html", "body"]
    private static let containers = breaks.union(["ul", "ol", "li", "blockquote", "thead", "tbody", "tfoot", "tr", "td", "th",
                                                  "h1", "h2", "h3", "h4", "h5", "h6"])
    private static let void: Set = ["br", "hr", "img", "input", "meta", "link", "wbr", "col"]
    private static let known = containers.union(marks.keys).union(["a", "code", "kbd", "samp", "tt", "pre", "script", "style", "head",
                                                                   "span", "u", "font", "small", "sub", "sup", "mark", "ins", "abbr", "cite", "label"])

    private static func attribute(_ name: String, in attributes: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\b\#(name)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, options: .caseInsensitive),
              let match = regex.firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)) else { return nil }
        return (1...3).lazy.compactMap { Range(match.range(at: $0), in: attributes) }.first.map { unescaped(String(attributes[$0])) }
    }

    /// `html` with its character references (`&amp;`, `&#39;`, `&#x27;`) as the characters they name:
    /// for code, which markdown shows as written.
    static func unescaped(_ html: String) -> String {
        guard html.contains("&"), let regex = try? NSRegularExpression(pattern: "&(#x[0-9a-f]+|#[0-9]+|[a-z]+);", options: .caseInsensitive) else { return html }
        var out = html
        // Last first: a replacement leaves the ranges before it where they were.
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard let range = Range(match.range, in: out), let reference = Range(match.range(at: 1), in: out) else { continue }
            let name = out[reference].lowercased()
            let scalar = name.hasPrefix("#x") ? UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init)
                : name.hasPrefix("#") ? UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init) : references[name]
            if let scalar { out.replaceSubrange(range, with: String(Character(scalar))) }
        }
        return out
    }

    private static let references: [String: Unicode.Scalar] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
}
