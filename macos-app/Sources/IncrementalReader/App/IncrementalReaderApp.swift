import AppKit
import SwiftUI

@main
struct IncrementalReaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    private let bridge: IRCoreBridge
    @StateObject private var timer: ActivityTimer
    @StateObject private var store: AppStore
    @StateObject private var typography: TypographySettings
    private let keyMonitor: KeyboardMonitor

    init() {
        let b = IRCoreBridge()
        let t = ActivityTimer()
        let s = AppStore(bridge: b, timer: t)
        let ty = TypographySettings()
        self.bridge = b
        _timer = StateObject(wrappedValue: t)
        _store = StateObject(wrappedValue: s)
        _typography = StateObject(wrappedValue: ty)
        self.keyMonitor = KeyboardMonitor(store: s, typography: ty)
    }

    var body: some Scene {
        WindowGroup("Incremental Reader") {
            MainSplitView(store: store, typography: typography, timer: timer)
                .frame(minWidth: 760, minHeight: 520)
                .onAppear {
                    appDelegate.onTerminateFlush = { [bridge] in
                        bridge.flushStateSync()
                        if UserDefaults.standard.bool(forKey: "kopia_auto_on_quit") {
                            let custom = UserDefaults.standard.string(forKey: "kopia_bin_path") ?? "/opt/homebrew/bin/kopia"
                            let incMedia = UserDefaults.standard.object(forKey: "kopia_include_media") as? Bool ?? true
                            if let bin = KopiaRunner.detectBinary(customPath: custom),
                               let stage = try? bridge.prepareKopiaStaging(includeMedia: incMedia) {
                                let proc = Process()
                                proc.executableURL = URL(fileURLWithPath: bin)
                                proc.arguments = ["snapshot", "create", stage.staging_dir, "--description", "Incremental Reader Auto Quit Backup"]
                                try? proc.run()
                            }
                        }
                    }
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 Incremental Reader (\(AppBuildInfo.version))") { store.openAbout() }
            }

            CommandGroup(replacing: .newItem) {
                Button("新建文章 / 节点…") { store.openNewArticle() }
                    .keyboardShortcut("n", modifiers: .command)
                Button("导入材料 (SuperMemo / Markdown / URL)…") { store.openImport() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("导出当前卡组 / 节点…") { store.openExport() }
                    .keyboardShortcut("e", modifiers: .command)
                Button("Kopia 安全快照备份…") { store.openKopiaBackup() }
                Divider()
                Button("立即落盘 RWKV 状态快照") {
                    bridge.flushStateSync()
                    store.notify("✓ RWKV 状态快照已原子落盘")
                }
            }

            CommandGroup(replacing: .undoRedo) {
                Button("撤销上一步复习 / 操作") { store.undoLast() }
                    .keyboardShortcut("z", modifiers: .command)
            }

            CommandMenu("学习 Study") {
                Button("FTS5 全文检索跳转…") { store.openQuickJump() }
                    .keyboardShortcut("k", modifiers: .command)
                Button("在知识树定位当前节点") { store.locateCurrentInTree() }
                    .keyboardShortcut("c", modifiers: .option)
                Button("回到复习队列队首") { store.refreshQueueFast(selectHead: true) }
                    .keyboardShortcut("q", modifiers: .option)
                Divider()
                Button("摘录选中文本 (Extract)") { store.triggerExtract() }
                    .keyboardShortcut("x", modifiers: .option)
                Button("挖空选中文本 (Cloze)") { store.triggerCloze() }
                    .keyboardShortcut("z", modifiers: .option)
                Button("设置阅读点 (Reading Point)") { store.triggerSetReadingPoint() }
                    .keyboardShortcut("r", modifiers: .option)
                Button("调整优先级 (Priority)…") { store.openPriorityHUD() }
                    .keyboardShortcut("p", modifiers: .option)
                Button("编辑标题与来源引用…") { store.openReferences() }
                    .keyboardShortcut("q", modifiers: [.command, .shift])
                Divider()
                Button("删除当前卡片 / 节点…") { store.requestDeleteNode() }
                    .keyboardShortcut(.delete, modifiers: .command)
                Divider()
                Button("学习统计与卡组报告…") { store.openStatistics() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("离线评分映射 Benchmark…") { store.openBenchmark() }
            }

            CommandMenu("排版 Typography") {
                Button("放大字号") { typography.zoomIn() }
                    .keyboardShortcut("+", modifiers: .command)
                Button("缩小字号") { typography.zoomOut() }
                    .keyboardShortcut("-", modifiers: .command)
                Button("重置默认字号") { typography.resetZoom() }
                    .keyboardShortcut("0", modifiers: .command)
                Divider()
                Button("切换阅读窗口铺满宽度") { typography.fullWidth.toggle() }
            }
        }

        Settings {
            SettingsSheet(store: store, typography: typography)
        }
    }
}
