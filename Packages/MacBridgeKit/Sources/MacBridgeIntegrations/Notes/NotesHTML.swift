import Foundation
import MacBridgeCore

/// Builds the HTML that Notes stores, and decides when an existing note can be
/// rewritten without losing formatting the scripting interface can't round-trip.
enum NotesHTML {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The note's first line, which Notes uses as its title.
    static func title(_ title: String) -> String {
        "<div><h1>\(escape(title))</h1></div>"
    }

    /// Plain text, one `<div>` per line as Notes writes it.
    static func text(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "<div><br></div>" : "<div>\(escape(String($0)))</div>" }
            .joined()
    }

    static func body(_ text: String, format: NotesFormat) throws(ToolError) -> String {
        guard !text.isEmpty else { return "" }
        switch format {
        case .text: return Self.text(text)
        case .markdown: return try render(markdown: text)
        }
    }

    private static let safeTags: Set<String> = [
        "div", "br", "b", "strong", "i", "em", "u", "strike", "s", "span", "font",
        "h1", "h2", "h3", "p", "a", "tt", "code", "pre", "html", "head", "body", "meta", "sup", "sub",
    ]

    nonisolated(unsafe) private static let tagPattern = /<\/?\s*([a-zA-Z0-9]+)/

    /// Why a note's HTML can't be safely rewritten, or `nil` if it can.
    static func unsafeReason(_ html: String, attachmentCount: Int) -> String? {
        if attachmentCount > 0 {
            return "it has \(plural(attachmentCount, "attachment")) (images, files, drawings or links)"
        }
        let lower = html.lowercased()
        if lower.contains("<table") { return "it contains a table" }
        if lower.contains("<ul") || lower.contains("<ol") || lower.contains("<li") {
            return "it contains a list or checklist"
        }
        for match in lower.matches(of: tagPattern) {
            let tag = String(match.output.1)
            if !safeTags.contains(tag) {
                return "it contains formatting (<\(tag)>) that Notes' scripting interface can't preserve"
            }
        }
        return nil
    }

    static func render(markdown source: String) throws(ToolError) -> String {
        let text: AttributedString
        do {
            text = try AttributedString(
                markdown: source,
                options: .init(
                    allowsExtendedAttributes: true,
                    interpretedSyntax: .full,
                    failurePolicy: .throwError
                )
            )
        } catch {
            throw ToolError.invalidArgument("The Markdown couldn’t be read.", remedy: "Send plain text with format text instead.")
        }

        var html = ""
        var open: [(id: Int, tag: String)] = []
        var insideCodeBlock = false

        for run in text.runs {
            let blocks = Array((run.presentationIntent?.components ?? []).reversed())
            let common = zip(open, blocks).prefix { $0.0.id == $0.1.identity }.count
            for block in open[common...].reversed() {
                html += "</\(block.tag)>"
                if block.tag == "pre" { insideCodeBlock = false }
            }
            open.removeLast(open.count - common)

            for index in blocks.indices.dropFirst(common) {
                let block = blocks[index]
                if case .thematicBreak = block.kind {
                    html += "<hr>"
                    continue
                }
                let tag = tag(for: block.kind)
                var attributes = ""
                if case .orderedList = block.kind,
                   index + 1 < blocks.count,
                   case .listItem(let ordinal) = blocks[index + 1].kind,
                   ordinal != 1 {
                    attributes = " start=\"\(ordinal)\""
                }
                html += "<\(tag)\(attributes)>"
                if tag == "pre" { insideCodeBlock = true }
                open.append((block.identity, tag))
            }

            let rawText = String(text[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            var content: String
            if intent.contains(.lineBreak) {
                let trimmed = rawText.trimmingCharacters(in: .newlines)
                content = trimmed.isEmpty ? "<br>" : escape(trimmed) + "<br>"
            } else if intent.contains(.softBreak) {
                let trimmed = rawText.trimmingCharacters(in: .newlines)
                content = insideCodeBlock
                    ? (trimmed.isEmpty ? "\n" : escape(trimmed) + "\n")
                    : (trimmed.isEmpty ? " " : escape(trimmed) + " ")
            } else {
                content = escape(rawText)
            }

            if intent.contains(.code) { content = "<code>\(content)</code>" }
            if intent.contains(.strikethrough) { content = "<s>\(content)</s>" }
            if intent.contains(.emphasized) { content = "<em>\(content)</em>" }
            if intent.contains(.stronglyEmphasized) { content = "<strong>\(content)</strong>" }
            if let url = run.link,
               let scheme = url.scheme?.lowercased(),
               ["https", "http", "mailto"].contains(scheme) {
                content = "<a href=\"\(escape(url.absoluteString))\">\(content)</a>"
            }
            html += content
        }

        for block in open.reversed() {
            html += "</\(block.tag)>"
        }
        return html
    }

    private static func tag(for kind: PresentationIntent.Kind) -> String {
        switch kind {
        case .paragraph: "p"
        case .header(let level): "h\(min(max(level, 1), 6))"
        case .unorderedList: "ul"
        case .orderedList: "ol"
        case .listItem: "li"
        case .blockQuote: "blockquote"
        case .codeBlock: "pre"
        case .table: "table"
        case .tableHeaderRow, .tableRow: "tr"
        case .tableCell: "td"
        default: "div"
        }
    }
}
