import AppKit
import SwiftUI

enum ReaderTheme: String, CaseIterable, Identifiable {
    case system = "system"
    case paper = "paper"
    case dark = "dark"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .paper: return "暖纸色"
        case .dark: return "暖暗纸"
        }
    }
}

struct FontPreset: Identifiable {
    let id: String
    let label: String
    let cssFamily: String
}

final class TypographySettings: ObservableObject {
    static let presets: [FontPreset] = [
        FontPreset(id: "sf", label: "SF Pro", cssFamily: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', sans-serif"),
        FontPreset(id: "newyork", label: "New York", cssFamily: "ui-serif, 'New York', 'Songti SC', Georgia, serif"),
        FontPreset(id: "pingfang", label: "PingFang SC", cssFamily: "'PingFang SC', 'Hiragino Sans GB', -apple-system, sans-serif"),
        FontPreset(id: "charter", label: "Charter", cssFamily: "'Charter', 'Songti SC', Georgia, serif"),
        FontPreset(id: "georgia", label: "Georgia", cssFamily: "Georgia, 'Songti SC', serif"),
    ]

    @AppStorage("typo_font_family") var fontFamily: String = "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', sans-serif" {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_font_display_name") var fontDisplayName: String = "SF Pro" {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_font_size") var fontSize: Double = 16.0 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_line_height") var lineHeight: Double = 1.78 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_paragraph_spacing") var paragraphSpacing: Double = 0.72 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_content_width") var contentWidth: Double = 720.0 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_full_width") var fullWidth: Bool = false {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_card_min_height") var cardMinHeight: Double = 260.0 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_fill_height") var fillViewportHeight: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("typo_card_padding") var cardPadding: Double = 16.0 {
        willSet { objectWillChange.send() }
    }
    // Default to native macOS adaptive light/dark appearance (v2 key resets prior warm-paper default cleanly).
    @AppStorage("typo_theme_v2") var themeRaw: String = ReaderTheme.system.rawValue {
        willSet { objectWillChange.send() }
    }

    var theme: ReaderTheme {
        get { ReaderTheme(rawValue: themeRaw) ?? .system }
        set { themeRaw = newValue.rawValue }
    }

    var effectiveIsDark: Bool {
        switch theme {
        case .paper: return false
        case .dark: return true
        case .system:
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch theme {
        case .paper: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }

    /// Unified borderless reading canvas color (Apple Notes / Bear style).
    var canvasBgColor: Color {
        switch theme {
        case .system:
            return Color(nsColor: .textBackgroundColor)
        case .paper:
            return Color(red: 0.984, green: 0.969, blue: 0.933) // #fbf7ee
        case .dark:
            return Color(red: 0.125, green: 0.118, blue: 0.102) // #201e1a
        }
    }

    var windowBgColor: Color {
        canvasBgColor
    }

    func zoomIn() {
        fontSize = min(30.0, fontSize + 1.0)
    }

    func zoomOut() {
        fontSize = max(13.0, fontSize - 1.0)
    }

    func resetZoom() {
        fontSize = 16.0
    }

    func selectPreset(_ preset: FontPreset) {
        fontFamily = preset.cssFamily
        fontDisplayName = preset.label
    }

    func selectCustomSystemFont(_ font: NSFont) {
        let name = font.familyName ?? font.displayName ?? font.fontName
        fontDisplayName = name
        fontFamily = "'\(name)', 'PingFang SC', -apple-system, sans-serif"
    }
}
