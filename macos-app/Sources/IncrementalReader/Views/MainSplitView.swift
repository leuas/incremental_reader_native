import AppKit
import SwiftUI

enum SidebarTab: String, CaseIterable, Identifiable {
    case tree = "tree"
    case queue = "queue"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .tree: return "知识树"
        case .queue: return "队列"
        }
    }
}

struct MainSplitView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var typography: TypographySettings
    let timer: ActivityTimer

    final class LocalUI: ObservableObject {
        @Published var showInspector: Bool = true
        @Published var showTypographyPopover: Bool = false
        @Published var sidebarTab: SidebarTab = .tree
    }
    @StateObject private var ui = LocalUI()
    @FocusState private var treeSearchFocused: Bool

    var body: some View {
        Group {
            if let status = store.appStatus, !status.ready {
                setupView(status: status)
            } else {
                mainWorkspace
            }
        }
        .preferredColorScheme(typography.preferredColorScheme)
        .onChange(of: store.treeSearchFocusTrigger) { _ in
            ui.sidebarTab = .tree
            treeSearchFocused = true
        }
        .sheet(isPresented: sheetBinding(.newArticle)) {
            NewArticleSheet(store: store)
        }
        .sheet(isPresented: sheetBinding(.importSheet)) {
            ImportSheet(store: store)
        }
        .sheet(isPresented: sheetBinding(.benchmark)) {
            BenchmarkSheet(store: store)
        }
        .sheet(isPresented: sheetBinding(.references)) {
            ReferencesSheet(store: store)
        }
        .sheet(isPresented: sheetBinding(.settings)) {
            SettingsSheet(store: store, typography: typography)
        }
        .sheet(isPresented: sheetBinding(.statistics)) {
            StatisticsSheet(store: store)
        }
        .sheet(isPresented: sheetBinding(.exportSheet)) {
            ExportSheet(store: store)
        }
        .sheet(isPresented: sheetBinding(.kopiaBackup)) {
            KopiaBackupSheet(store: store)
        }
        .sheet(isPresented: sheetBinding(.about)) {
            AboutSheet(store: store)
        }
    }

    private func sheetBinding(_ target: ActiveModal) -> Binding<Bool> {
        Binding(
            get: { store.activeModal == target },
            set: { if !$0 && store.activeModal == target { store.activeModal = .none } }
        )
    }

    private func setupView(status: AppStatus) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "book.pages.fill")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text("Incremental Reader")
                .font(.title.bold())
            Text(status.error ?? "请选择 rwkv-big-instant-only 模型文件夹以启动原生 RWKV 引擎。")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text("数据库路径：\(status.db_path)")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Button(store.busyMessage.isEmpty ? "选择 rwkv-big-instant-only 模型文件夹…" : store.busyMessage) {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = false
                panel.prompt = "选择模型目录"
                if panel.runModal() == .OK, let url = panel.url {
                    store.configureModelDir(url.path)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!store.busyMessage.isEmpty)
        }
        .padding(40)
        .frame(minWidth: 540, minHeight: 360)
    }

    private var toolbarSubtitle: String {
        let done = store.todayDone
        let left = "今日 \(done.items) 卡 · \(done.topics) 篇"
        if let q = store.queueData {
            return "\(left)  |  待复习 \(q.due_item_count) 卡 · \(q.due_topic_count) 篇"
        }
        return left
    }

    private var mainWorkspace: some View {
        ZStack {
            VStack(spacing: 0) {
                NavigationSplitView {
                    sidebarContent
                        .navigationSplitViewColumnWidth(min: 210, ideal: 268, max: 440)
                } detail: {
                    HStack(spacing: 0) {
                        CenterReaderPane(store: store, typography: typography, timer: timer)
                        if ui.showInspector {
                            Divider()
                            InspectorPane(store: store, timer: timer)
                                .frame(width: 264)
                                .background(.ultraThinMaterial)
                        }
                    }
                }
                .navigationTitle(store.isEditingReader ? "Incremental Reader · 编辑中" : "Incremental Reader")
                .navigationSubtitle(toolbarSubtitle)
                .toolbarBackground(.visible, for: .windowToolbar)
                .toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        Button { store.navigateBack() } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(!store.canGoBack)
                        .help("上一个浏览内容 (⌥←)")

                        Button { store.navigateForward() } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(!store.canGoForward)
                        .help("下一个浏览内容 (⌥→)")

                        Button { store.locateCurrentInTree() } label: {
                            Image(systemName: "scope")
                        }
                        .help("在知识树中定位当前节点 (⌥C)")
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { store.undoLast() } label: {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        .help("撤销上一步 (⌘Z)")

                        Button { store.openNewArticle() } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .help("新建文章 (⌘N)")

                        Button { store.openQuickJump() } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .help("FTS5 全文检索 (⌘K)")

                        Button { store.openImport() } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .help("导入 SuperMemo / Markdown / 网页")

                        Button { ui.showTypographyPopover.toggle() } label: {
                            Image(systemName: "textformat.size")
                        }
                        .popover(isPresented: $ui.showTypographyPopover, arrowEdge: .bottom) {
                            TypographyPopover(typography: typography)
                        }
                        .help("排版字体与阅读画布设置")

                        Button { store.openStatistics() } label: {
                            Image(systemName: "chart.bar")
                        }
                        .help("学习统计与卡组报告 (⌘⇧R)")

                        Menu {
                            Button("学习统计与报告…") { store.openStatistics() }
                            Button("导出当前卡组…") { store.openExport() }
                            Button("Kopia 安全快照备份…") { store.openKopiaBackup() }
                            Divider()
                            Button("评分映射离线 Benchmark…") { store.openBenchmark() }
                            Divider()
                            Button("关于 Incremental Reader (\(AppBuildInfo.version))…") { store.openAbout() }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .help("报告、导出与 Kopia 备份")

                        Button { ui.showInspector.toggle() } label: {
                            Image(systemName: "sidebar.right")
                        }
                        .help("显示/隐藏右侧属性检视器")
                    }
                }

                // Subtle inline progress banner only when busy
                if !store.busyMessage.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(store.busyMessage).font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(.bar)
                }
            }

            // Floating Spotlight-style Cmd+K FTS5 Quick Jump Overlay
            if store.activeModal == .quickJump {
                QuickJumpOverlay(store: store)
            }

            // Floating Alt+P Priority HUD Overlay
            if store.activeModal == .priorityHUD {
                PriorityHUDOverlay(store: store)
            }

            // Subtle Floating Toast
            if !store.toastMessage.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(store.toastMessage)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
                            )
                            .shadow(color: Color.black.opacity(0.12), radius: 10, y: 4)
                            .padding(.trailing, 18)
                            .padding(.bottom, 18)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            Picker("", selection: $ui.sidebarTab) {
                ForEach(SidebarTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if ui.sidebarTab == .tree {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索 \(store.treeNodes.count) 节点 (⌘⇧F)…", text: $store.treeSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .focused($treeSearchFocused)
                    if !store.treeSearchQuery.isEmpty {
                        Button {
                            store.treeSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.bottom, 6)

                KnowledgeTreeView(
                    nodes: store.treeNodes,
                    treeVersion: store.treeVersion,
                    activeNodeId: store.activeDetail?.node.id,
                    searchQuery: store.treeSearchQuery,
                    locateTrigger: store.locateNodeTrigger,
                    onSelectNode: { store.selectNodeFromUI($0) },
                    onReorderNode: { nid, tid, pos in store.reorderNode(nodeId: nid, targetId: tid, position: pos) },
                    onDeleteNode: { store.requestDeleteNode($0) }
                )
            } else {
                sidebarQueueList
            }
        }
        .background(.ultraThinMaterial)
    }

    private var sidebarQueueList: some View {
        VStack(spacing: 0) {
            HStack {
                if let q = store.queueData {
                    Text("共 \(q.queue.count) 项待处理")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("队列加载中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    store.refreshQueueFast(selectHead: true)
                } label: {
                    Label("队首", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .help("刷新并回到复习队列队首 (⌥Q)")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)

            ScrollView {
                LazyVStack(spacing: 2) {
                    if let items = store.queueData?.queue, !items.isEmpty {
                        ForEach(items) { item in
                            let isSelected = store.activeDetail?.node.id == item.node_id
                            Button {
                                store.selectNodeFromUI(item.node_id)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: item.node_type == "item" ? "rectangle.stack" : "doc.text")
                                        .font(.system(size: 12))
                                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                        .frame(width: 15)
                                    Text(item.title.replacingOccurrences(of: "\n", with: " "))
                                        .font(.system(size: 13))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    if let p = item.p_imm {
                                        Text(String(format: "%.0f%%", p * 100))
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                    } else {
                                        Text("\(Int(item.priority.rounded()))%")
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 27)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        Text("队列为空")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 24)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 10)
            }
        }
    }
}
