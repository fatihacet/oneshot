import Foundation

/// A plain index.html for an uploaded folder that has none of its own, linking to each file.
public enum FolderListingPage {
    public static func html(title: String, files: [(path: String, href: String)]) -> String {
        let items = files
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            .map { "<li><a href=\"\(escape($0.href))\">\(escape($0.path))</a></li>" }
            .joined(separator: "\n")
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title>
        <style>
        body { font: 15px -apple-system, system-ui, sans-serif; max-width: 720px; margin: 40px auto; padding: 0 16px; }
        li { margin: 6px 0; overflow-wrap: anywhere; }
        @media (prefers-color-scheme: dark) { body { background: #1e1e1e; color: #ddd; } a { color: #6cb4ff; } }
        </style>
        </head>
        <body>
        <h1>\(escape(title))</h1>
        <ul>
        \(items)
        </ul>
        </body>
        </html>

        """
    }

    /// Percent-encodes each component of a relative path for use in an href.
    public static func relativeHref(for path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/", "?", "#", ";"])) ?? String($0) }
            .joined(separator: "/")
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
