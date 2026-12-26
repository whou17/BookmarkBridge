import Foundation

/// Exports bookmarks into Safari-native Netscape Bookmark HTML (`<!DOCTYPE NETSCAPE-Bookmark-file-1>`)
/// compatible with Safari's `File -> Import From -> Bookmarks HTML File...`.
/// Automatically filters non-HTTP(S) URLs (such as long `javascript:` bookmarklets that crash
/// macOS Safari's `WBSNetscapeBookmarkFileReader` importer).
public enum NetscapeBookmarkHTMLExporter {
    public static func renderHTML(
        from snapshot: BrowserSnapshot,
        barTitle: String = "Favorites"
    ) -> String {
        var lines: [String] = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "\t<HTML>",
            "\t<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "\t<Title>Bookmarks</Title>",
            "\t<H1>Bookmarks</H1>"
        ]

        if !snapshot.rootBarChildren.isEmpty {
            lines.append("\t<DT><H3 FOLDED>\(escapeHTML(barTitle))</H3>")
            lines.append("\t<DL><p>")
            appendNodes(snapshot.rootBarChildren, indent: "\t\t", to: &lines)
            lines.append("\t</DL><p>")
        }

        if !snapshot.rootMenuChildren.isEmpty {
            lines.append("\t<DL><p>")
            appendNodes(snapshot.rootMenuChildren, indent: "\t\t", to: &lines)
            lines.append("\t</DL><p>")
        }

        lines.append("</HTML>")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func export(snapshot: BrowserSnapshot, to url: URL) throws {
        let html = renderHTML(from: snapshot)
        try Data(html.utf8).write(to: url, options: .atomic)
    }

    private static func appendNodes(_ nodes: [BrowserBookmarkNode], indent: String, to lines: inout [String]) {
        for node in nodes {
            switch node.nodeType {
            case .folder:
                lines.append("\(indent)<DT><H3 FOLDED>\(escapeHTML(sanitizeText(node.title)))</H3>")
                lines.append("\(indent)<DL><p>")
                appendNodes(node.children, indent: indent + "\t", to: &lines)
                lines.append("\(indent)</DL><p>")
            case .bookmark:
                guard let rawURL = node.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                      isSafariImportSafeURL(rawURL) else {
                    continue
                }
                let href = escapeHTML(rawURL)
                let title = escapeHTML(sanitizeText(node.title))
                lines.append("\(indent)<DT><A HREF=\"\(href)\">\(title)</A>")
            }
        }
    }

    private static func isSafariImportSafeURL(_ url: String) -> Bool {
        let lower = url.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return false
        }
        return !url.unicodeScalars.contains { $0.value < 0x20 }
    }

    private static func sanitizeText(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { $0.value >= 0x20 })
    }

    private static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
