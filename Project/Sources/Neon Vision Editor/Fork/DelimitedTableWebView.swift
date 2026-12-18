// FORK: Renders CSV/TSV table view as an HTML table inside WKWebView, reusing
// the markdown preview's table sort + filter enhancer. Replaces the native
// SwiftUI delimited table so selection, copy, and visual style match the
// markdown preview.
//
// The inline <script> tag approach won't work: content JS is disabled on these
// preview surfaces for safety, so the enhancer is installed as a WKUserScript
// in `.defaultClient` via `installMarkdownPreviewTableToolsBridge`.

import SwiftUI
import WebKit

#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

@MainActor
struct DelimitedTableWebView {
    let header: [String]
    let rows: [[String]]
    let preferDarkMode: Bool
    let truncatedNote: String?
    let documentID: UUID?

    fileprivate func html() -> String {
        return DelimitedTableWebViewRenderer.html(
            header: header,
            rows: rows,
            preferDarkMode: preferDarkMode,
            truncatedNote: truncatedNote
        )
    }
}

// MARK: - macOS

#if os(macOS)
extension DelimitedTableWebView: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        installMarkdownPreviewTableToolsBridge(in: config.userContentController)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        webView.allowsBackForwardNavigationGestures = false
        let payload = html()
        context.coordinator.lastHTML = payload
        context.coordinator.documentID = documentID
        webView.loadHTMLString(payload, baseURL: nil)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let payload = html()
        let documentChanged = context.coordinator.documentID != documentID
        guard documentChanged || context.coordinator.lastHTML != payload else { return }
        context.coordinator.lastHTML = payload
        context.coordinator.documentID = documentID
        webView.loadHTMLString(payload, baseURL: nil)
    }

    @MainActor
    final class Coordinator {
        var lastHTML: String = ""
        var documentID: UUID?
    }
}
#endif

// MARK: - iOS / visionOS

#if os(iOS) || os(visionOS)
extension DelimitedTableWebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        installMarkdownPreviewTableToolsBridge(in: config.userContentController)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        let payload = html()
        context.coordinator.lastHTML = payload
        context.coordinator.documentID = documentID
        webView.loadHTMLString(payload, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let payload = html()
        let documentChanged = context.coordinator.documentID != documentID
        guard documentChanged || context.coordinator.lastHTML != payload else { return }
        context.coordinator.lastHTML = payload
        context.coordinator.documentID = documentID
        webView.loadHTMLString(payload, baseURL: nil)
    }

    @MainActor
    final class Coordinator {
        var lastHTML: String = ""
        var documentID: UUID?
    }
}
#endif

// MARK: - HTML renderer

enum DelimitedTableWebViewRenderer {
    nonisolated static func html(
        header: [String],
        rows: [[String]],
        preferDarkMode: Bool,
        truncatedNote: String?
    ) -> String {
        let columnCount = max(header.count, rows.map { $0.count }.max() ?? 0)
        let normalizedHeader: [String]
        if header.isEmpty && columnCount > 0 {
            normalizedHeader = (1...columnCount).map { "Column \($0)" }
        } else {
            normalizedHeader = header
        }

        var body = "<table><thead><tr>"
        for cell in normalizedHeader {
            body += "<th>\(escapeHTML(cell))</th>"
        }
        body += "</tr></thead><tbody>"
        for row in rows {
            body += "<tr>"
            for columnIndex in 0..<columnCount {
                let cell = columnIndex < row.count ? row[columnIndex] : ""
                body += "<td>\(escapeHTML(cell))</td>"
            }
            body += "</tr>"
        }
        body += "</tbody></table>"

        let note: String
        if let truncatedNote, !truncatedNote.isEmpty {
            note = "<p class=\"nve-truncated-note\">\(escapeHTML(truncatedNote))</p>"
        } else {
            note = ""
        }

        let scheme = preferDarkMode ? "dark" : "light"
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="\(scheme)">
        <style>
        :root { color-scheme: \(scheme); }
        html, body {
          margin: 0; padding: 0;
          background: transparent;
          color: \(preferDarkMode ? "#e5e7eb" : "#1f2328");
          font: -apple-system-body;
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", Helvetica, Arial, sans-serif;
          -webkit-text-size-adjust: 100%;
        }
        main.content {
          display: block;
          padding: 16px 20px 28px;
          max-width: 100%;
          box-sizing: border-box;
        }
        main.content table {
          border-collapse: collapse;
          font-size: 13px;
          font-variant-numeric: tabular-nums;
          width: max-content;
          min-width: 100%;
        }
        main.content thead th {
          position: sticky; top: 0;
          background: \(preferDarkMode ? "#1f2328" : "#f6f8fa");
          z-index: 1;
          text-align: left;
          font-weight: 600;
          padding: 8px 12px;
          border-bottom: 1px solid \(preferDarkMode ? "rgba(255,255,255,0.14)" : "rgba(0,0,0,0.12)");
          white-space: nowrap;
        }
        main.content tbody td {
          padding: 6px 12px;
          border-bottom: 1px solid \(preferDarkMode ? "rgba(255,255,255,0.08)" : "rgba(0,0,0,0.06)");
          vertical-align: top;
          white-space: pre;
        }
        main.content tbody tr:nth-child(even) td {
          background: \(preferDarkMode ? "rgba(255,255,255,0.03)" : "rgba(0,0,0,0.025)");
        }
        main.content tbody tr:hover td {
          background: \(preferDarkMode ? "rgba(99,102,241,0.12)" : "rgba(59,130,246,0.08)");
        }
        .nve-truncated-note {
          margin: 10px 20px 16px;
          font-size: 12px;
          color: \(preferDarkMode ? "#9ca3af" : "#6b7280");
        }
        \(embeddedTableToolsCSS)
        </style>
        </head>
        <body data-nve-table-tools="1">
        <main class="content">
        \(body)
        </main>
        \(note)
        </body>
        </html>
        """
    }

    nonisolated static func escapeHTML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for c in s {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(c)
            }
        }
        return out
    }

    // Inline the markdown preview table-tools CSS so the filter input / sort
    // arrow styling here matches the markdown surface without a cross-file
    // string dependency at render time.
    nonisolated static let embeddedTableToolsCSS: String = #"""
    .nve-table-wrap { margin: 0; padding: 0 20px 20px; }
    .nve-table-filter {
      display: block; width: 100%; max-width: 320px;
      margin: 0 0 10px 0; padding: 6px 10px;
      font: inherit; font-size: 13px;
      border: 1px solid rgba(127,127,127,0.35);
      border-radius: 6px;
      background: transparent;
      color: inherit;
      box-sizing: border-box;
      -webkit-appearance: none;
      appearance: none;
    }
    .nve-table-filter:focus { outline: none; border-color: #4a9eff; }
    .nve-sort-arrow { opacity: 0.45; font-size: 0.85em; margin-left: 4px; }
    main.content th[data-nve-sort-dir="asc"] .nve-sort-arrow,
    main.content th[data-nve-sort-dir="desc"] .nve-sort-arrow { opacity: 1; }
    main.content th { user-select: none; cursor: pointer; }
    """#
}
