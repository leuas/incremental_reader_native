import AppKit
import SwiftUI

// MARK: - 1. Spotlight-Style Cmd+K FTS5 Quick Jump Overlay
struct QuickJumpOverlay: View {
    final class LocalUI: ObservableObject {
        @Published var query: String = ""
        @Published var hits: [SearchHit] = []
        @Published var selectedIdx: Int = 0
    }

    @ObservedObject var store: AppStore
    @StateObject private var ui = LocalUI()
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { store.activeModal = .none }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    TextField("⌘K SQLite FTS5 全文检索标题、正文与答案…", text: $ui.query)
                        .textFieldStyle(.plain)
                        .font(.title3)
                        .focused($focused)
                        .onSubmit { jumpSelected() }
                    Button("Esc") { store.activeModal = .none }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(14)

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if ui.query.trimmingCharacters(in: .whitespaces).isEmpty {
                            Text("输入任意中英文关键词，毫秒级检索全部 Topic 与 Item")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(14)
                        } else if ui.hits.isEmpty {
                            Text("未找到匹配节点")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(14)
                        } else {
                            ForEach(Array(ui.hits.enumerated()), id: \.element.id) { idx, hit in
                                Button {
                                    store.activeModal = .none
                                    store.selectNodeFromUI(hit.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 8) {
                                            Text(hit.node_type.prefix(1).uppercased())
                                                .font(.caption2.bold())
                                                .frame(width: 18, height: 18)
                                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                            Text(hit.title)
                                                .fontWeight(.semibold)
                                                .lineLimit(1)
                                            Spacer()
                                            Text(hit.status == "dismissed" ? "归档" : "\(Int(hit.priority.rounded()))%")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        if !hit.snippet.isEmpty {
                                            Text(hit.snippet)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .padding(.leading, 26)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(idx == ui.selectedIdx ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 360)
            }
            .frame(width: 620)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.15), lineWidth: 1))
            .shadow(radius: 24)
            .padding(.bottom, 120)
        }
        .onAppear { focused = true }
        .onChange(of: ui.query) { q in
            let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { ui.hits = []; ui.selectedIdx = 0; return }
            Task {
                let res = (try? store.bridge.searchNodes(query: trimmed, limit: 25)) ?? []
                await MainActor.run {
                    ui.hits = res
                    ui.selectedIdx = 0
                }
            }
        }
    }

    private func jumpSelected() {
        guard ui.hits.indices.contains(ui.selectedIdx) else { return }
        let hit = ui.hits[ui.selectedIdx]
        store.activeModal = .none
        store.selectNodeFromUI(hit.id)
    }
}

// MARK: - 2. Alt+P Lightweight Priority HUD (Auto-Selected Number -> Enter Confirm -> Enter Next!)
struct PriorityHUDOverlay: View {
    final class LocalUI: ObservableObject {
        @Published var draft: String = "50"
    }

    @ObservedObject var store: AppStore
    @StateObject private var ui = LocalUI()
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { store.activeModal = .none }

            VStack(alignment: .leading, spacing: 12) {
                Text("调整优先级 Priority (0% 最高 · 100% 最低)")
                    .font(.headline)
                if let title = store.activeDetail?.node.title {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                TextField("0–100", text: $ui.draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .focused($focused)
                    .onSubmit { commit() }

                Slider(
                    value: Binding(
                        get: { min(100, max(0, Double(ui.draft) ?? 50)) },
                        set: { ui.draft = String(format: "%.1f", $0) }
                    ),
                    in: 0...100,
                    step: 0.5
                )

                HStack {
                    Spacer()
                    Button("取消 (Esc)") { store.activeModal = .none }
                        .buttonStyle(.bordered)
                    Button("确认 (Enter)") { commit() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.15), lineWidth: 1))
            .shadow(radius: 20)
        }
        .onAppear {
            if let p = store.activeDetail?.node.priority {
                ui.draft = String(format: "%.1f", p)
            }
            focused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            }
        }
    }

    private func commit() {
        if let val = Double(ui.draft) {
            store.savePriority(val)
        }
        store.activeModal = .none
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}

// MARK: - 3. Cmd+N New Article Sheet
struct NewArticleSheet: View {
    final class LocalUI: ObservableObject {
        @Published var nodeType: String = "topic"
        @Published var title: String = ""
        @Published var source: String = ""
        @Published var priority: Double = 30.0
        @Published var bodyText: String = ""
        @Published var answerText: String = ""
    }

    @ObservedObject var store: AppStore
    @StateObject private var ui = LocalUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("新建知识节点 (⌘N)").font(.headline)
            Picker("类型", selection: $ui.nodeType) {
                Text("Topic (文章/摘录)").tag("topic")
                Text("Item (问答卡片)").tag("item")
                Text("Concept (顶层分支)").tag("concept")
            }
            .pickerStyle(.segmented)

            TextField("标题", text: $ui.title).textFieldStyle(.roundedBorder)
            HStack {
                TextField("来源 Source（可选）", text: $ui.source).textFieldStyle(.roundedBorder)
                TextField("优先级", value: $ui.priority, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
            }
            Text("正文 / 问题").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $ui.bodyText)
                .font(.body)
                .frame(height: 150)
                .border(Color.secondary.opacity(0.25))

            if ui.nodeType == "item" {
                Text("答案").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $ui.answerText)
                    .font(.body)
                    .frame(height: 70)
                    .border(Color.secondary.opacity(0.25))
            }

            HStack {
                Spacer()
                Button("取消") { store.activeModal = .none }
                Button("创建") { create() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private func create() {
        var html = ui.bodyText
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix("<") ? $0 : "<p>\($0.replacingOccurrences(of: "\n", with: "<br>"))</p>" }
            .joined(separator: "\n")
        if !ui.source.trimmingCharacters(in: .whitespaces).isEmpty {
            html += "\n<hr class=\"sm-ref-hr\"><div class=\"sm-ref-block\"><b>#SuperMemo Reference:</b><br><b>#Title: \(ui.title)</b><br><b>#Source: \(ui.source)</b></div>"
        }
        let payload = CreateNodePayload(
            node_type: ui.nodeType,
            title: ui.title.trimmingCharacters(in: .whitespaces).isEmpty ? "未命名文章" : ui.title,
            parent_id: store.activeDetail?.node.id,
            content_html: html,
            answer_html: ui.answerText,
            priority: ui.priority
        )
        Task {
            if let created = try? store.bridge.createNode(payload) {
                await MainActor.run {
                    store.treeNodes.append(created.toTreeNode())
                    store.activeModal = .none
                    store.notify("✓ 已创建 \(created.node_type) #\(created.id)")
                }
                await store.loadNode(created.id)
            }
        }
    }
}

// MARK: - 4. SuperMemo References Sheet (Cmd+Shift+Q / Option+S)
struct ReferencesSheet: View {
    final class LocalUI: ObservableObject {
        @Published var refTitle: String = ""
        @Published var refSource: String = ""
        @Published var refAuthor: String = ""
        @Published var refDate: String = ""
        @Published var syncTitle: Bool = true
    }

    @ObservedObject var store: AppStore
    @StateObject private var ui = LocalUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SuperMemo 引用与来源 (Title / Source)").font(.headline)

            if !store.lastSelectedText.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已选中文本：\(store.lastSelectedText.prefix(80))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("设为 Title") { ui.refTitle = store.lastSelectedText }.controlSize(.small)
                        Button("设为 Source") { ui.refSource = store.lastSelectedText }.controlSize(.small)
                        Button("设为 Author") { ui.refAuthor = store.lastSelectedText }.controlSize(.small)
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }

            TextField("#Title（标题）", text: $ui.refTitle).textFieldStyle(.roundedBorder)
            TextField("#Source（来源 URL / 书名）", text: $ui.refSource).textFieldStyle(.roundedBorder)
            HStack {
                TextField("#Author（作者）", text: $ui.refAuthor).textFieldStyle(.roundedBorder)
                TextField("#Date（日期）", text: $ui.refDate).textFieldStyle(.roundedBorder)
            }
            Toggle("同时将 #Title 同步为当前节点标题", isOn: $ui.syncTitle)
                .font(.caption)

            HStack {
                Spacer()
                Button("取消") { store.activeModal = .none }
                Button("保存引用") { save() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            guard let node = store.activeDetail?.node else { return }
            ui.refTitle = extractField("Title", from: node.content_html) ?? node.title
            ui.refSource = extractField("Source", from: node.content_html) ?? ""
            ui.refAuthor = extractField("Author", from: node.content_html) ?? ""
            ui.refDate = extractField("Date", from: node.content_html) ?? ""
        }
    }

    private func extractField(_ name: String, from html: String) -> String? {
        let plain = html.replacingOccurrences(of: "<[^>]+>", with: "\n", options: .regularExpression)
        let pattern = "(?i)#?\(name)\\s*:\\s*(.+)"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: plain, range: NSRange(location: 0, length: (plain as NSString).length)) else {
            return nil
        }
        return (plain as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        guard let node = store.activeDetail?.node else { return }
        var base = node.content_html
        if let range = base.range(of: #"<hr[^>]*>\s*(?:<[^>]+>)*\s*#SuperMemo Reference:"#, options: [.regularExpression, .caseInsensitive]) {
            base = String(base[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var lines: [String] = []
        if !ui.refTitle.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("<b>#Title: \(ui.refTitle)</b>") }
        if !ui.refAuthor.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("<b>#Author: \(ui.refAuthor)</b>") }
        if !ui.refSource.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("<b>#Source: \(ui.refSource)</b>") }
        if !ui.refDate.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("<b>#Date: \(ui.refDate)</b>") }

        let newHtml = lines.isEmpty ? base : "\(base)\n<hr class=\"sm-ref-hr\"><div class=\"sm-ref-block\"><b>#SuperMemo Reference:</b><br>\(lines.joined(separator: "<br>"))</div>"
        store.saveContentHTML(newHtml)
        if ui.syncTitle && !ui.refTitle.trimmingCharacters(in: .whitespaces).isEmpty {
            store.saveTitle(ui.refTitle)
        }
        store.activeModal = .none
    }
}

// MARK: - 5. 3-Tab Native Import Sheet (SuperMemo XML | Markdown | Web URL)
struct ImportSheet: View {
    final class LocalUI: ObservableObject {
        @Published var tab: String = "supermemo"
        @Published var xmlPath: String = ""
        @Published var histPath: String = ""
        @Published var mdPath: String = ""
        @Published var webUrl: String = ""
        @Published var priority: Double = 30.0
    }

    @ObservedObject var store: AppStore
    @StateObject private var ui = LocalUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("导入渐进阅读材料").font(.headline)
            Picker("", selection: $ui.tab) {
                Text("SuperMemo XML").tag("supermemo")
                Text("Markdown (.md)").tag("markdown")
                Text("网页 URL 抓取").tag("url")
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if ui.tab == "supermemo" {
                fileRow("1. SuperMemo XML (.xml)", path: ui.xmlPath) {
                    if let p = pickFile(exts: ["xml"]) { ui.xmlPath = p }
                }
                fileRow("2. Repetition History (.txt，可选)", path: ui.histPath) {
                    if let p = pickFile(exts: ["txt", "csv"]) { ui.histPath = p }
                }
                HStack {
                    Spacer()
                    Button("取消") { store.activeModal = .none }
                    Button("开始导入并重放 RWKV") {
                        let xp = ui.xmlPath, hp = ui.histPath
                        store.activeModal = .none
                        store.busyMessage = "Rust 原生引擎正在导入并重放 RWKV 历史..."
                        Task {
                            defer { Task { @MainActor in store.busyMessage = "" } }
                            do {
                                let res = try store.bridge.importSupermemo(xmlPath: xp, historyPath: hp.isEmpty ? nil : hp)
                                await store.refreshAll(selectHead: true)
                                await MainActor.run {
                                    store.notify("✓ 导入完成：\(res.import_stats.nodes_imported) 节点，\(res.import_stats.reviews_imported) 条复习")
                                }
                            } catch {
                                await MainActor.run { store.notify("导入失败: \(error.localizedDescription)") }
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ui.xmlPath.isEmpty)
                }
            } else if ui.tab == "markdown" {
                fileRow("选择本地 Markdown 文件 (.md)", path: ui.mdPath) {
                    if let p = pickFile(exts: ["md", "markdown", "txt"]) { ui.mdPath = p }
                }
                HStack {
                    Text("初始优先级 (0% 最高)").font(.caption)
                    TextField("30", value: $ui.priority, format: .number).textFieldStyle(.roundedBorder).frame(width: 72)
                }
                HStack {
                    Spacer()
                    Button("取消") { store.activeModal = .none }
                    Button("导入为 Topic") {
                        let mp = ui.mdPath, pid = store.activeDetail?.node.id, pr = ui.priority
                        store.activeModal = .none
                        Task {
                            do {
                                let created = try store.bridge.importMarkdown(mdPath: mp, parentId: pid, priority: pr)
                                await MainActor.run {
                                    store.treeNodes.append(created.toTreeNode())
                                    store.notify("✓ 已导入 Markdown: \(created.title)")
                                }
                                await store.loadNode(created.id)
                            } catch {
                                await MainActor.run { store.notify("导入失败: \(error.localizedDescription)") }
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ui.mdPath.isEmpty)
                }
            } else {
                TextField("https://example.com/article", text: $ui.webUrl).textFieldStyle(.roundedBorder)
                HStack {
                    Text("初始优先级 (0% 最高)").font(.caption)
                    TextField("30", value: $ui.priority, format: .number).textFieldStyle(.roundedBorder).frame(width: 72)
                }
                HStack {
                    Spacer()
                    Button("取消") { store.activeModal = .none }
                    Button("抓取并导入为 Topic") {
                        let u = ui.webUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                        let pid = store.activeDetail?.node.id, pr = ui.priority
                        store.activeModal = .none
                        store.busyMessage = "正在抓取网页正文..."
                        Task {
                            defer { Task { @MainActor in store.busyMessage = "" } }
                            do {
                                let created = try store.bridge.importWebUrl(url: u, parentId: pid, priority: pr)
                                await MainActor.run {
                                    store.treeNodes.append(created.toTreeNode())
                                    store.notify("✓ 已抓取网页 Topic: \(created.title)")
                                }
                                await store.loadNode(created.id)
                            } catch {
                                await MainActor.run { store.notify("网页抓取失败: \(error.localizedDescription)") }
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ui.webUrl.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private func fileRow(_ label: String, path: String, onPick: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("选择文件…", action: onPick)
                Text(path.isEmpty ? "未选择" : path)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func pickFile(exts: [String]) -> String? {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        return p.runModal() == .OK ? p.url?.path : nil
    }
}

// MARK: - 6. Offline Mapping Benchmark Sheet
struct BenchmarkSheet: View {
    final class LocalUI: ObservableObject {
        @Published var mappings: MappingsListResponse?
        @Published var report: BenchmarkComparison?
        @Published var running: Bool = false
    }

    @ObservedObject var store: AppStore
    @StateObject private var ui = LocalUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("0–5 → 1–4 评分映射与离线 Benchmark").font(.headline)

            if let m = ui.mappings {
                ForEach(m.profiles) { prof in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(prof.name).fontWeight(.semibold)
                                if m.active_profile == prof.name {
                                    Text("当前激活")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                                }
                            }
                            Text(prof.mapping.sorted { $0.key < $1.key }.map { "\($0.key)→\($0.value)" }.joined(separator: "  "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("切换并重放") {
                            ui.running = true
                            Task {
                                defer { Task { @MainActor in ui.running = false } }
                                if let rep = try? store.bridge.activateMapping(profileName: prof.name) {
                                    let updated = try? store.bridge.listMappings()
                                    await MainActor.run {
                                        ui.mappings = updated
                                        store.notify("已切换为 \(prof.name)（\(String(format: "%.2fs", rep.duration_sec))）")
                                        store.refreshQueueFast(selectHead: true)
                                    }
                                }
                            }
                        }
                        .disabled(ui.running)
                    }
                    .padding(10)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            Button(ui.running ? "正在原生 C99 重放计算中…" : "运行离线对比 Benchmark (固定真值 y = grade_raw ≥ 3)") {
                ui.running = true
                Task {
                    defer { Task { @MainActor in ui.running = false } }
                    if let res = try? store.bridge.runBenchmark() {
                        await MainActor.run {
                            ui.report = res
                            store.notify("Benchmark 完成，推荐：\(res.recommended_profile)")
                        }
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(ui.running)

            if let rep = ui.report {
                VStack(spacing: 6) {
                    HStack {
                        Text("方案").frame(maxWidth: .infinity, alignment: .leading)
                        Text("样本数").frame(width: 64, alignment: .trailing)
                        Text("LogLoss").frame(width: 72, alignment: .trailing)
                        Text("Brier").frame(width: 72, alignment: .trailing)
                        Text("RMSE").frame(width: 72, alignment: .trailing)
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    Divider()
                    ForEach(rep.results) { r in
                        HStack {
                            Text(r.profile_name).frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(r.total_events)").frame(width: 64, alignment: .trailing)
                            Text(String(format: "%.4f", r.log_loss)).frame(width: 72, alignment: .trailing)
                            Text(String(format: "%.4f", r.brier_score)).frame(width: 72, alignment: .trailing)
                            Text(String(format: "%.4f", r.rmse_bins)).frame(width: 72, alignment: .trailing)
                        }
                        .font(.caption.monospacedDigit())
                        .padding(.vertical, 4)
                        .background(r.profile_name == rep.recommended_profile ? Color.green.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            }

            HStack {
                Spacer()
                Button("关闭") { store.activeModal = .none }
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear {
            ui.mappings = try? store.bridge.listMappings()
        }
    }
}

// MARK: - 7. Native macOS Settings Sheet (Scheduling + Typography Sync)
struct SettingsSheet: View {
    final class LocalUI: ObservableObject {
        @Published var form: AppSettingsModel = AppSettingsModel()
    }

    @ObservedObject var store: AppStore
    @ObservedObject var typography: TypographySettings
    @StateObject private var ui = LocalUI()

    var body: some View {
        TabView {
            Form {
                Section("目标留存率 R_target(P)") {
                    Toggle("按优先级动态目标留存率", isOn: $ui.form.dynamic_retention_enabled)
                    if ui.form.dynamic_retention_enabled {
                        HStack {
                            Text("最高优先级 R_max (P=0%)")
                            Spacer()
                            TextField("", value: $ui.form.dynamic_retention_max, format: .number).frame(width: 70)
                        }
                        HStack {
                            Text("最低优先级 R_min (P=100%)")
                            Spacer()
                            TextField("", value: $ui.form.dynamic_retention_min, format: .number).frame(width: 70)
                        }
                    } else {
                        HStack {
                            Text("固定目标留存率")
                            Spacer()
                            TextField("", value: $ui.form.desired_retention, format: .number).frame(width: 70)
                        }
                    }
                }

                Section("Topic : Item 穿插比例") {
                    HStack {
                        Button("1:3 标准") { ui.form.topic_item_ratio = TopicItemRatio(topics: 1, items: 3) }
                        Button("1:5 偏复习") { ui.form.topic_item_ratio = TopicItemRatio(topics: 1, items: 5) }
                        Button("纯阅读") { ui.form.topic_item_ratio = TopicItemRatio(topics: 1, items: 0) }
                        Button("纯复习") { ui.form.topic_item_ratio = TopicItemRatio(topics: 0, items: 1) }
                    }
                    .controlSize(.small)
                    HStack {
                        Text("Topic 份数")
                        TextField("", value: $ui.form.topic_item_ratio.topics, format: .number).frame(width: 55)
                        Text("Item 份数")
                        TextField("", value: $ui.form.topic_item_ratio.items, format: .number).frame(width: 55)
                    }
                }

                Section("Priority 偏好权重与扰动") {
                    VStack(alignment: .leading) {
                        Picker("Item 排序策略", selection: $ui.form.item_sort_mode) {
                        Text("积压恢复 · 高 R 先救").tag("backlog_rescue")
                        Text("日常维护 · 低 R 优先").tag("lowest_r")
                    }
                    .pickerStyle(.segmented)
                    Text(ui.form.item_sort_mode == "lowest_r"
                         ? "日常模式：优先拉回遗忘紧迫度最高（低 R）的到期卡。"
                         : "积压恢复：优先抢救濒危但易救活（高 R）且高优先级的到期卡，避免被僵尸卡拖垮。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Item Priority 权重 W(P): \(Int(ui.form.item_priority_weight * 100))%")
                        Slider(value: $ui.form.item_priority_weight, in: 0...1, step: 0.05)
                    }
                    VStack(alignment: .leading) {
                        Text("Topic 优先级 vs 新近度：优先级 \(Int(ui.form.topic_priority_weight * 100))% / 新近度 \(100 - Int(ui.form.topic_priority_weight * 100))%")
                        Slider(value: $ui.form.topic_priority_weight, in: 0...1, step: 0.05)
                    }
                    Toggle("Topic 同优先级当日轻微扰动 (±0.02)", isOn: $ui.form.topic_daily_jitter)
                }

                Section("评分模式与默认配额") {
                    Picker("评分界面", selection: $ui.form.grading_mode) {
                        Text("SuperMemo 0–5 档").tag("0-5")
                        Text("Anki 1–4 档").tag("1-4")
                    }
                    HStack {
                        Text("每日 Topic 配额")
                        TextField("", value: $ui.form.default_daily_topic_quota, format: .number).frame(width: 60)
                        Text("每日 Item 配额")
                        TextField("", value: $ui.form.default_daily_item_quota, format: .number).frame(width: 60)
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("RWKV 调度", systemImage: "slider.horizontal.3") }

            ScrollView {
                TypographyPopover(typography: typography)
                    .frame(maxWidth: .infinity)
            }
            .tabItem { Label("Aa 排版与窗口", systemImage: "textformat.size") }
        }
        .padding(.bottom, 8)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("取消") { store.activeModal = .none }
                Button("保存设置") {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    DispatchQueue.main.async {
                        store.saveSettings(ui.form)
                        store.activeModal = .none
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
            .background(.bar)
        }
        .frame(width: 540, height: 520)
        .onAppear { ui.form = store.settings }
    }
}
