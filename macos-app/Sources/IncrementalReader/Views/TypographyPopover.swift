import AppKit
import SwiftUI

final class SystemFontPickerBridge: NSObject {
    static let shared = SystemFontPickerBridge()
    var onFontSelected: ((NSFont) -> Void)?

    @objc func changeFont(_ sender: Any?) {
        guard let mgr = sender as? NSFontManager else { return }
        let selected = mgr.convert(NSFont.systemFont(ofSize: 16))
        onFontSelected?(selected)
    }

    func openPanel(currentName: String, onSelect: @escaping (NSFont) -> Void) {
        self.onFontSelected = onSelect
        let mgr = NSFontManager.shared
        mgr.target = self
        mgr.action = #selector(changeFont(_:))
        if let f = NSFont(name: currentName, size: 16) {
            mgr.setSelectedFont(f, isMultiple: false)
        }
        mgr.orderFrontFontPanel(nil)
    }
}

/// Native macOS "Aa 排版与阅读画布" Popover with adaptive themes, curated fonts, NSFontPanel, and sizing.
struct TypographyPopover: View {
    @ObservedObject var typography: TypographySettings
    private let fontPicker = SystemFontPickerBridge.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("排版与阅读画布")
                .font(.headline)

            // 1. Theme Picker (System Adaptive first, Warm Paper & Dark Paper optional)
            VStack(alignment: .leading, spacing: 6) {
                Text("配色主题").font(.caption).foregroundStyle(.secondary)
                Picker("", selection: $typography.themeRaw) {
                    ForEach(ReaderTheme.allCases) { t in
                        Text(t.label).tag(t.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Divider()

            // 2. Font Family Presets + System NSFontPanel
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("字体").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(typography.fontDisplayName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                    ForEach(TypographySettings.presets) { preset in
                        Button(preset.label) {
                            typography.selectPreset(preset)
                        }
                        .buttonStyle(.bordered)
                        .tint(typography.fontDisplayName == preset.label ? .accentColor : .secondary)
                        .controlSize(.small)
                    }
                }
                Button("选择系统已安装字体…") {
                    fontPicker.openPanel(currentName: typography.fontDisplayName) { font in
                        typography.selectCustomSystemFont(font)
                    }
                }
                .controlSize(.small)
            }

            Divider()

            // 3. Font Size, Line Height, Paragraph Spacing
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("字号 (⌘+/⌘-/⌘0)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("A-") { typography.zoomOut() }.controlSize(.mini)
                    Text("\(Int(typography.fontSize)) pt")
                        .font(.caption.monospacedDigit())
                        .frame(width: 40)
                    Button("A+") { typography.zoomIn() }.controlSize(.mini)
                    Button("复位") { typography.resetZoom() }.controlSize(.mini)
                }
                Slider(value: $typography.fontSize, in: 13...30, step: 1)

                HStack {
                    Text("行高").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.2f", typography.lineHeight)).font(.caption.monospacedDigit())
                }
                Slider(value: $typography.lineHeight, in: 1.3...2.2, step: 0.05)

                HStack {
                    Text("段落间距").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.2f em", typography.paragraphSpacing)).font(.caption.monospacedDigit())
                }
                Slider(value: $typography.paragraphSpacing, in: 0.4...1.4, step: 0.05)
            }

            Divider()

            // 4. Borderless Reading Canvas Width & Padding
            VStack(alignment: .leading, spacing: 8) {
                Toggle("正文铺满可用宽度", isOn: $typography.fullWidth)
                    .font(.caption)
                if !typography.fullWidth {
                    HStack {
                        Text("阅读宽度（悬停左右边缘可拖拽）").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(typography.contentWidth)) px").font(.caption.monospacedDigit())
                    }
                    Slider(value: $typography.contentWidth, in: 480...1200, step: 10)
                }

                HStack {
                    Text("正文顶部留白").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(typography.cardPadding)) px").font(.caption.monospacedDigit())
                }
                Slider(value: $typography.cardPadding, in: 6...44, step: 2)
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}
