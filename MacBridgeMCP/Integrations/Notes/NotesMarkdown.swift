import Foundation

enum NotesMarkdown {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func render(_ source: String) throws -> String {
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
            throw ToolError.invalid("Could not parse the note’s Markdown.")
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
