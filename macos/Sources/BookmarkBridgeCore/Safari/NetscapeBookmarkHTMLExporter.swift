import Foundation

/// Exports bookmarks into standard Netscape Bookmark HTML (`<!DOCTYPE NETSCAPE-Bookmark-file-1>`)
/// compatible with Safari's official `File -> Import From -> Bookmarks HTML File...`,
/// allowing Safari itself to commit native CloudKit CRDT records to iCloud/iPhone.
public enum NetscapeBookmarkHTMLExporter {
    public static func renderHTML(
        from snapshot: BrowserSnapshot,
        barTitle: String = "个人收藏",
        menuTitle: String = "书签菜单"
    ) -> String {
        var lines: [String] = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<!-- Exported by BookmarkBridge for official Safari / iCloud import -->",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>"
        ]

        if !snapshot.rootBarChildren.isEmpty {
            lines.append("    <DT><H3 FOLDED PERSONAL_TOOLBAR_FOLDER=\"true\">\(escapeHTML(barTitle))</H3>")
            lines.append("    <DL><p>")
            appendNodes(snapshot.rootBarChildren, indent: "        ", to: &lines)
            lines.append("    </DL><p>")
        }

        if !snapshot.rootMenuChildren.isEmpty {
            lines.append("    <DT><H3 FOLDED>\(escapeHTML(menuTitle))</H3>")
            lines.append("    <DL><p>")
            appendNodes(snapshot.rootMenuChildren, indent: "        ", to: &lines)
            lines.append("    </DL><p>")
        }

        lines.append("</DL><p>")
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
                lines.append("\(indent)<DT><H3 FOLDED>\(escapeHTML(node.title))</H3>")
                lines.append("\(indent)<DL><p>")
                appendNodes(node.children, indent: indent + "    ", to: &lines)
                lines.append("\(indent)</DL><p>")
            case .bookmark:
                let href = escapeHTML(node.url ?? "")
                let title = escapeHTML(node.title)
                lines.append("\(indent)<DT><A HREF=\"\(href)\">\(title)</A>")
            }
        }
    }

    private static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
