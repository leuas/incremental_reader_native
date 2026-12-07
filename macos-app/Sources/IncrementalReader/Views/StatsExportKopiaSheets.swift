import AppKit
import SwiftUI

// MARK: - 1. Statistics & Report Sheet

struct StatisticsSheet: View {
    @ObservedObject var store: AppStore

    final class LocalUI: ObservableObject {
        @Published var stats: CollectionStats?
        @Published var loading: Bool = true
        @Published var errorMsg: String = ""
    }
    @StateObject private var ui = LocalUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("学习统计与卡组报告", systemImage: "chart.bar.doc.horizontal")
                    .font(.headline)
                Spacer()
                Button("刷新") { loadStats() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("导出卡组…") {
                    store.activeModal = .exportSheet
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("关闭") { store.activeModal = .none }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            if ui.loading && ui.stats == nil {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在统计 18,000+ 节点数据…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !ui.errorMsg.isEmpty {
                Text(ui.errorMsg)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let s = ui.stats {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        // Top KPI Cards
                        LazyVGrid(columns: [
                            GridItem(.flexible()),
                            GridItem(.flexible()),
                            GridItem(.flexible()),
                            GridItem(.flexible())
                        ], spacing: 10) {
                            kpiCard("活跃卡片 / 文章", "\(s.active_items) / \(s.active_topics)", sub: "共 \(s.total_nodes) 节点 · 归档 \(s.dismissed_count)")
                            kpiCard("今日完成", "\(s.today_items) 卡 · \(s.today_topics) 篇", sub: "今日专注 \(formatMinutes(s.today_duration_ms))")
                            kpiCard("历史总复习", "\(s.total_reviews)", sub: "含导入与实时记录")
                            kpiCard("综合通过率", String(format: "%.1f%%", s.pass_rate * 100), sub: "grade ≥ 3 占比")
                        }

                        // 14-Day Activity Bar Chart
                        GroupBox("近 14 天学习活跃度（蓝=卡片 · 绿=文章）") {
                            let maxTotal = max(1, s.daily_activity.map { $0.items + $0.topics }.max() ?? 1)
                            HStack(alignment: .bottom, spacing: 6) {
                                ForEach(s.daily_activity) { day in
                                    let total = day.items + day.topics
                                    let barH = CGFloat(total) / CGFloat(maxTotal) * 96.0
                                    let itemH = total > 0 ? barH * CGFloat(day.items) / CGFloat(total) : 0
                                    let topicH = total > 0 ? barH * CGFloat(day.topics) / CGFloat(total) : 0
                                    VStack(spacing: 4) {
                                        Text(total > 0 ? "\(total)" : "")
                                            .font(.system(size: 9).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        VStack(spacing: 0) {
                                            if topicH > 0 {
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(Color.green.opacity(0.75))
                                                    .frame(height: max(2, topicH))
                                            }
                                            if itemH > 0 {
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(Color.accentColor.opacity(0.85))
                                                    .frame(height: max(2, itemH))
                                            }
                                            if total == 0 {
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(Color.secondary.opacity(0.15))
                                                    .frame(height: 3)
                                            }
                                        }
                                        .frame(maxWidth: .infinity)
                                        Text(String(day.date.suffix(5)))
                                            .font(.system(size: 9).monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                    }
                                    .help("\(day.date): \(day.items) 卡 · \(day.topics) 篇 · \(formatMinutes(day.duration_ms))")
                                }
                            }
                            .frame(height: 132, alignment: .bottom)
                            .padding(.top, 6)
                        }

                        // Retention & Priority Buckets Side-by-Side
                        HStack(alignment: .top, spacing: 12) {
                            GroupBox("RWKV 记忆留存分布（活跃卡片）") {
                                bucketList(s.retention_buckets, tint: .accentColor)
                            }
                            GroupBox("优先级分布（活跃节点）") {
                                bucketList(s.priority_buckets, tint: .orange)
                            }
                        }

                        // Concept Breakdown Table
                        GroupBox("各 Concept 卡组明细") {
                            VStack(spacing: 0) {
                                HStack {
                                    Text("Concept").frame(maxWidth: .infinity, alignment: .leading)
                                    Text("文章").frame(width: 56, alignment: .trailing)
                                    Text("卡片").frame(width: 64, alignment: .trailing)
                                    Text("归档").frame(width: 56, alignment: .trailing)
                                    Text("平均优先级").frame(width: 76, alignment: .trailing)
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                                Divider()
                                ForEach(s.concept_breakdown.prefix(25)) { row in
                                    HStack {
                                        Text(row.title)
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Text("\(row.topics)").monospacedDigit().frame(width: 56, alignment: .trailing)
                                        Text("\(row.items)").monospacedDigit().frame(width: 64, alignment: .trailing)
                                        Text("\(row.dismissed)").monospacedDigit().foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                                        Text(String(format: "%.0f%%", row.avg_priority)).monospacedDigit().foregroundStyle(.secondary).frame(width: 76, alignment: .trailing)
                                    }
                                    .font(.caption)
                                    .padding(.vertical, 5)
                                    Divider().opacity(0.4)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(18)
        .frame(width: 700, height: 580)
        .onAppear { loadStats() }
    }

    private func loadStats() {
        ui.loading = true
        ui.errorMsg = ""
        let bridge = store.bridge
        Task.detached {
            do {
                let res = try bridge.getStats()
                await MainActor.run {
                    ui.stats = res
                    ui.loading = false
                }
            } catch {
                await MainActor.run {
                    ui.errorMsg = error.localizedDescription
                    ui.loading = false
                }
            }
        }
    }

    private func kpiCard(_ title: String, _ value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.bold).monospacedDigit())
            Text(sub).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func bucketList(_ buckets: [BucketCount], tint: Color) -> some View {
        let maxC = max(1, buckets.map(\.count).max() ?? 1)
        return VStack(spacing: 7) {
            ForEach(buckets) { b in
                HStack(spacing: 8) {
                    Text(b.label)
                        .font(.caption)
                        .frame(width: 82, alignment: .leading)
                    GeometryReader { g in
                        let w = max(2, g.size.width * CGFloat(b.count) / CGFloat(maxC))
                        RoundedRectangle(cornerRadius: 3)
                            .fill(tint.opacity(0.75))
                            .frame(width: w, height: 8)
                            .frame(maxHeight: .infinity, alignment: .center)
                    }
                    .frame(height: 14)
                    Text("\(b.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func formatMinutes(_ ms: Int64) -> String {
        let mins = Int(ms / 60000)
        if mins >= 60 {
            return "\(mins / 60)h \(mins % 60)m"
        }
        return "\(mins) 分钟"
    }
}

// MARK: - 2. Export Collection Sheet

struct ExportSheet: View {
    @ObservedObject var store: AppStore

    final class LocalUI: ObservableObject {
        @Published var scope: String = "all"       // "all" | "current"
        @Published var format: String = "json"     // "json" | "markdown" | "anki_tsv"
        @Published var exporting: Bool = false
        @Published var resultMsg: String = ""
    }
    @StateObject private var ui = LocalUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("导出卡组与笔记", systemImage: "square.and.arrow.up")
                .font(.headline)

            Form {
                Section("导出范围") {
                    Picker("范围", selection: $ui.scope) {
                        Text("全部活跃卡组（\(store.treeNodes.count) 节点）").tag("all")
                        if let cur = store.activeDetail?.node {
                            Text("当前节点及子树：\(cur.title)").tag("current")
                        }
                    }
                    .pickerStyle(.radioGroup)
                }

                Section("导出格式") {
                    Picker("格式", selection: $ui.format) {
                        Text("完整 JSON 备份 (.json) — 含正文、答案、优先级与调度参数").tag("json")
                        Text("Markdown 笔记 (.md) — 适合导入 Obsidian / Bear / Notion").tag("markdown")
                        Text("Anki 制表符卡片 (.tsv) — 导出全部 Item 正反面与标签").tag("anki_tsv")
                    }
                    .pickerStyle(.radioGroup)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            if !ui.resultMsg.isEmpty {
                Text(ui.resultMsg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("取消") { store.activeModal = .none }
                Button(ui.exporting ? "正在导出…" : "选择保存位置并导出…") {
                    runExport()
                }
                .buttonStyle(.borderedProminent)
                .disabled(ui.exporting)
            }
        }
        .padding(18)
        .frame(width: 520, height: 390)
    }

    private func runExport() {
        let ext: String
        switch ui.format {
        case "markdown": ext = "md"
        case "anki_tsv": ext = "tsv"
        default: ext = "json"
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "incremental_reader_export.\(ext)"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let rootId: Int64 = (ui.scope == "current") ? (store.activeDetail?.node.id ?? 0) : 0
        let fmt = ui.format
        ui.exporting = true
        ui.resultMsg = ""
        let bridge = store.bridge
        Task.detached {
            do {
                let res = try bridge.exportCollection(rootId: rootId, format: fmt, outputPath: url.path)
                await MainActor.run {
                    ui.exporting = false
                    ui.resultMsg = "✓ 已导出 \(res.node_count) 个节点（含 \(res.item_count) 张卡片）至 \(url.lastPathComponent)"
                    store.notify("✓ 导出成功：\(url.lastPathComponent)")
                }
            } catch {
                await MainActor.run {
                    ui.exporting = false
                    ui.resultMsg = "导出失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - 3. Kopia Backup Integration Sheet

enum KopiaRunner {
    static func detectBinary(customPath: String) -> String? {
        let candidates = [
            customPath.trimmingCharacters(in: .whitespacesAndNewlines),
            "/opt/homebrew/bin/kopia",
            "/usr/local/bin/kopia",
            "/usr/bin/kopia",
        ].filter { !$0.isEmpty }
        for c in candidates {
            if FileManager.default.isExecutableFile(atPath: c) {
                return c
            }
        }
        return nil
    }

    static func runProcess(binary: String, args: [String]) -> (Int32, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let out = String(data: data, encoding: .utf8) ?? ""
            return (proc.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}

struct KopiaBackupSheet: View {
    @ObservedObject var store: AppStore

    @AppStorage("kopia_bin_path") private var customKopiaPath: String = "/opt/homebrew/bin/kopia"
    @AppStorage("kopia_include_media") private var includeMedia: Bool = true
    @AppStorage("kopia_auto_on_quit") private var autoOnQuit: Bool = false

    final class LocalUI: ObservableObject {
        @Published var detectedPath: String = ""
        @Published var repoStatus: String = "检测中…"
        @Published var running: Bool = false
        @Published var logOutput: String = ""
    }
    @StateObject private var ui = LocalUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Kopia 安全快照备份", systemImage: "externaldrive.badge.checkmark")
                    .font(.headline)
                Spacer()
                Button("刷新状态") { checkKopiaStatus() }
                    .controlSize(.small)
            }

            Form {
                Section("Kopia CLI 与仓库状态") {
                    TextField("kopia 可执行文件路径", text: $customKopiaPath)
                        .onSubmit { checkKopiaStatus() }
                    LabeledContent("检测状态") {
                        Text(ui.detectedPath.isEmpty ? "未找到 kopia（请 brew install kopia）" : ui.detectedPath)
                            .font(.caption)
                            .foregroundStyle(ui.detectedPath.isEmpty ? Color.orange : Color.secondary)
                    }
                    LabeledContent("仓库连接") {
                        Text(ui.repoStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Section("备份策略（SQLite Online Backup 安全一致性快照）") {
                    Toggle("包含 SuperMemo 本地媒体目录 (data/media/)", isOn: $includeMedia)
                    Toggle("退出应用 (⌘Q) 时自动后台触发 Kopia 快照", isOn: $autoOnQuit)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(height: 230)

            if !ui.logOutput.isEmpty {
                ScrollView {
                    Text(ui.logOutput)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(height: 120)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
            }

            HStack {
                Button("查看最近快照列表") {
                    listSnapshots()
                }
                .disabled(ui.detectedPath.isEmpty || ui.running)

                Spacer()
                Button("关闭") { store.activeModal = .none }
                Button(ui.running ? "正在执行安全快照…" : "立即备份到 Kopia") {
                    runBackupNow()
                }
                .buttonStyle(.borderedProminent)
                .disabled(ui.detectedPath.isEmpty || ui.running)
            }
        }
        .padding(18)
        .frame(width: 580, height: 470)
        .onAppear { checkKopiaStatus() }
    }

    private func checkKopiaStatus() {
        let custom = customKopiaPath
        Task.detached {
            guard let bin = KopiaRunner.detectBinary(customPath: custom) else {
                await MainActor.run {
                    ui.detectedPath = ""
                    ui.repoStatus = "未检测到 kopia CLI"
                }
                return
            }
            let (code, out) = KopiaRunner.runProcess(binary: bin, args: ["repository", "status"])
            let firstLine = out.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? out
            await MainActor.run {
                ui.detectedPath = bin
                ui.repoStatus = (code == 0) ? "已连接：\(firstLine)" : "未连接仓库（请先在终端运行 kopia repository connect）"
            }
        }
    }

    private func listSnapshots() {
        guard !ui.detectedPath.isEmpty else { return }
        let bin = ui.detectedPath
        ui.running = true
        Task.detached {
            let (_, out) = KopiaRunner.runProcess(binary: bin, args: ["snapshot", "list", "--all", "--max-results", "15"])
            await MainActor.run {
                ui.running = false
                ui.logOutput = out.isEmpty ? "(暂无快照记录)" : out
            }
        }
    }

    private func runBackupNow() {
        guard !ui.detectedPath.isEmpty else { return }
        let bin = ui.detectedPath
        let incMedia = includeMedia
        ui.running = true
        ui.logOutput = "[1/2] 正在执行 RWKV 落盘 + SQLite Online Backup 一致性暂存…"
        let bridge = store.bridge
        Task.detached {
            do {
                let stage = try bridge.prepareKopiaStaging(includeMedia: incMedia)
                let dbMB = String(format: "%.1f MB", Double(stage.db_size_bytes) / 1_048_576.0)
                await MainActor.run {
                    ui.logOutput = "[1/2] 一致性快照已就绪（reader.db \(dbMB)，媒体 \(stage.media_files_staged) 个文件）\n[2/2] 正在调用 kopia snapshot create…"
                }
                let (code, out) = KopiaRunner.runProcess(
                    binary: bin,
                    args: [
                        "snapshot", "create", stage.staging_dir,
                        "--description", "Incremental Reader Safe Snapshot"
                    ]
                )
                await MainActor.run {
                    ui.running = false
                    ui.logOutput += "\n\n\(out)"
                    if code == 0 {
                        store.notify("✓ Kopia 安全快照已完成")
                    } else {
                        store.notify("Kopia 备份返回错误码 \(code)")
                    }
                }
            } catch {
                await MainActor.run {
                    ui.running = false
                    ui.logOutput = "暂存失败：\(error.localizedDescription)"
                }
            }
        }
    }
}


// MARK: - 4. About Incremental Reader Sheet

enum AppBuildInfo {
    static let version = "v2.8.0"
    static let buildTag = "2026.12.03 · Backlog Rescue + Topic Recency"
}

struct AboutSheet: View {
    @ObservedObject var store: AppStore

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "book.pages.fill")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 6)

            VStack(spacing: 4) {
                Text("Incremental Reader")
                    .font(.title2.weight(.bold))
                Text("\(AppBuildInfo.version)  (\(AppBuildInfo.buildTag))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Form {
                Section("运行环境") {
                    LabeledContent("核心引擎") {
                        Text("Rust ir_core + C99 RWKV-Big (Accelerate)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("当前节点数") {
                        Text("\(store.treeNodes.count) 节点")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("数据库路径") {
                        Text(store.appStatus?.db_path ?? "—")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    LabeledContent("媒体目录") {
                        Text(store.appStatus?.media_dir ?? "—")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(height: 185)

            HStack {
                Spacer()
                Button("关闭") { store.activeModal = .none }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            }
        }
        .padding(18)
        .frame(width: 480, height: 370)
    }
}
