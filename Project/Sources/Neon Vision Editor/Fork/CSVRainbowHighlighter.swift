import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Rainbow column coloring for CSV/TSV in text/source view.
/// Values at the same column index get the same hue, so rows read as
/// vertically-aligned color stripes. Regex-based highlighting cannot do
/// index-based coloring, so this runs as a dedicated per-line pass.
public nonisolated enum ForkCSVRainbow {

    /// Ten evenly-spaced hues that cycle across columns. Columns beyond the
    /// palette size wrap, which matches the "repeat-per-column" behavior of
    /// the user's prior editor. Each entry is appearance-aware: a bit more
    /// saturated and brighter in dark mode, deeper and more saturated in
    /// light mode, so the stripes read on both themes.
    public static let palette: [Color] = (0..<10).map(makeHue)

    private static func makeHue(_ index: Int) -> Color {
        let hue = CGFloat(index) / 10.0
        #if canImport(AppKit)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let dark = isDark(appearance)
            let saturation: CGFloat = dark ? 0.78 : 0.90
            let brightness: CGFloat = dark ? 0.98 : 0.55
            return NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1.0)
        })
        #else
        return Color(hue: Double(hue), saturation: 0.80, brightness: 0.80)
        #endif
    }

    #if canImport(AppKit)
    private static func isDark(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: [
            .aqua,
            .darkAqua,
            .vibrantLight,
            .vibrantDark,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
        ])
        switch match {
        case .darkAqua?, .vibrantDark?, .accessibilityHighContrastDarkAqua?:
            return true
        default:
            return false
        }
    }
    #endif

    /// Picks the delimiter for the file by looking at the first non-empty line
    /// and counting tabs vs commas. TSVs usually have zero commas in that line
    /// and several tabs, and CSVs vice versa.
    public static func detectDelimiter(in text: NSString) -> unichar {
        let comma: unichar = 0x2C
        let tab: unichar = 0x09
        let newline: unichar = 0x0A
        let length = text.length
        guard length > 0 else { return comma }
        var i = 0
        // Skip leading blank lines.
        while i < length, text.character(at: i) == newline { i += 1 }
        var commas = 0
        var tabs = 0
        while i < length {
            let c = text.character(at: i)
            if c == newline { break }
            if c == comma { commas += 1 }
            else if c == tab { tabs += 1 }
            i += 1
        }
        return tabs > commas ? tab : comma
    }

    /// Splits a single line into (field UTF-16 range, column index) tuples,
    /// honoring RFC-4180-style double-quoted fields with "" escapes. The
    /// delimiter character itself is excluded from each field range, so it
    /// keeps the editor's base text color rather than taking on a hue.
    public static func fieldRanges(in line: NSString, delimiter: unichar) -> [(NSRange, Int)] {
        let length = line.length
        guard length > 0 else { return [] }
        var ranges: [(NSRange, Int)] = []
        var i = 0
        var column = 0
        var fieldStart = 0
        var inQuotes = false
        let quote: unichar = 0x22
        while i < length {
            let c = line.character(at: i)
            if c == quote {
                if inQuotes, i + 1 < length, line.character(at: i + 1) == quote {
                    i += 2
                    continue
                }
                inQuotes.toggle()
                i += 1
                continue
            }
            if !inQuotes, c == delimiter {
                ranges.append((NSRange(location: fieldStart, length: i - fieldStart), column))
                column += 1
                fieldStart = i + 1
            }
            i += 1
        }
        if fieldStart <= length {
            ranges.append((NSRange(location: fieldStart, length: length - fieldStart), column))
        }
        return ranges
    }

    /// Per-line color ranges ready to hand to the virtual editor.
    public static func colorRanges(line: NSString, delimiter: unichar) -> [(NSRange, Color)] {
        fieldRanges(in: line, delimiter: delimiter).map { (range, column) in
            (range, palette[column % palette.count])
        }
    }
}
